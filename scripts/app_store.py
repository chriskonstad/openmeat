#!/usr/bin/env python3
"""Pushes OpenMEAT's App Store listing and submits builds, via the App Store Connect API.

    scripts/app_store.py status             the app, its versions, and recent builds
    scripts/app_store.py metadata           docs/AppStoreListing.md, age rating, price, availability
    scripts/app_store.py screenshots        docs/screenshots/*.png as the 6.9" iPhone set
    scripts/app_store.py submit <build>     attach an uploaded build and submit it for review

The listing text lives in docs/AppStoreListing.md (each value is the fenced block under its
`###` heading). The version comes from MARKETING_VERSION in project.yml. Safe to re-run:
every command updates what's there instead of duplicating it, and `submit` never resubmits a
version that's already in review or on sale.

Credentials: Config/AppStoreConnect.env (git-ignored) or the environment, with ASC_KEY_ID,
ASC_ISSUER_ID and optionally ASC_KEY_PATH (default ~/.appstoreconnect/private_keys/
AuthKey_<ASC_KEY_ID>.p8). APP_STORE_CONNECT_API_KEY_ID / APP_STORE_CONNECT_ISSUER_ID work too.
Needs python3 with `cryptography`; nothing else outside the standard library.
"""
import base64, hashlib, json, os, pathlib, re, sys, time, urllib.error, urllib.request

ROOT = pathlib.Path(__file__).resolve().parent.parent
BUNDLE_ID = "org.openmeat.OpenMEAT"
LOCALE = "en-US"
BASE = "https://api.appstoreconnect.apple.com"
SCREENSHOT_TYPE = "APP_IPHONE_67"  # the 6.9" slot; App Store Connect scales it for smaller iPhones
SCREENSHOTS = ["live-cook", "notes", "sensors", "new-cook", "history", "login"]
LIMITS = {"Name": 30, "Subtitle": 30, "Promotional text": 170, "Keywords": 100,
          "Description": 4000, "Review notes": 4000}
# Version states that can still be edited and submitted.
EDITABLE = {"PREPARE_FOR_SUBMISSION", "DEVELOPER_REJECTED", "REJECTED", "METADATA_REJECTED",
            "INVALID_BINARY"}


# MARK: API client

def load_env():
    path = ROOT / "Config/AppStoreConnect.env"
    if path.exists():
        for line in path.read_text().splitlines():
            line = line.strip().removeprefix("export ")
            if line and not line.startswith("#") and "=" in line:
                key, value = line.split("=", 1)
                value = os.path.expanduser(os.path.expandvars(value.strip().strip('"').strip("'")))
                os.environ.setdefault(key.strip(), value)
    for short, long in (("ASC_KEY_ID", "APP_STORE_CONNECT_API_KEY_ID"), ("ASC_ISSUER_ID", "APP_STORE_CONNECT_ISSUER_ID")):
        if not os.environ.get(short) and os.environ.get(long):
            os.environ[short] = os.environ[long]
    if not os.environ.get("ASC_KEY_ID") or not os.environ.get("ASC_ISSUER_ID"):
        sys.exit("Set ASC_KEY_ID and ASC_ISSUER_ID (in Config/AppStoreConnect.env or the environment).")


def b64(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode()


_token = (0.0, "")


def token() -> str:
    """An ES256 JWT for the App Store Connect API, reused until it's nearly expired."""
    global _token
    if time.time() < _token[0]:
        return _token[1]
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec, utils

    key_id, issuer = os.environ["ASC_KEY_ID"], os.environ["ASC_ISSUER_ID"]
    key_path = os.environ.get("ASC_KEY_PATH") or str(pathlib.Path.home() / f".appstoreconnect/private_keys/AuthKey_{key_id}.p8")
    key = serialization.load_pem_private_key(pathlib.Path(key_path).read_bytes(), password=None)
    now = int(time.time())
    header = {"alg": "ES256", "kid": key_id, "typ": "JWT"}
    payload = {"iss": issuer, "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}
    signing_input = f"{b64(json.dumps(header).encode())}.{b64(json.dumps(payload).encode())}"
    r, s = utils.decode_dss_signature(key.sign(signing_input.encode(), ec.ECDSA(hashes.SHA256())))
    _token = (now + 600, f"{signing_input}.{b64(r.to_bytes(32, 'big') + s.to_bytes(32, 'big'))}")
    return _token[1]


def call(method: str, path: str, body=None):
    """(status, parsed JSON). HTTP errors come back as a status, so callers can handle 409s."""
    request = urllib.request.Request(BASE + path, method=method)
    request.add_header("Authorization", "Bearer " + token())
    data = None
    if body is not None:
        data = json.dumps(body).encode()
        request.add_header("Content-Type", "application/json")
    try:
        with urllib.request.urlopen(request, data, timeout=60) as response:
            raw = response.read()
            return response.status, (json.loads(raw) if raw else {})
    except urllib.error.HTTPError as error:
        raw = error.read()
        try:
            return error.code, json.loads(raw)
        except ValueError:
            return error.code, {"raw": raw.decode(errors="replace")}


def check(status, body, what):
    if status >= 300:
        errors = body.get("errors", [body])
        details = "; ".join(f"{e.get('title', '')}: {e.get('detail', '')}".strip(": ") for e in errors)
        sys.exit(f"{what} failed ({status}): {details}")
    return body


def get(path: str, what: str):
    return check(*call("GET", path), what).get("data")


def patch(kind: str, id: str, attributes: dict, what: str):
    return check(*call("PATCH", f"/v1/{kind}/{id}", {"data": {"type": kind, "id": id, "attributes": attributes}}), what)


def rel(kind: str, id: str):
    return {"data": {"type": kind, "id": id}}


# MARK: Listing and project

def listing() -> dict:
    """Every `### Heading` + fenced block in docs/AppStoreListing.md, length-checked."""
    text = (ROOT / "docs/AppStoreListing.md").read_text()
    values = {m.group(1).strip(): m.group(2).strip()
              for m in re.finditer(r"^### (.+?)\n+```[a-z]*\n(.*?)\n```", text, re.M | re.S)}
    for field, limit in LIMITS.items():
        if field not in values:
            sys.exit(f'docs/AppStoreListing.md has no "### {field}" block')
        if len(values[field]) > limit:
            sys.exit(f"{field} is {len(values[field])} characters; the App Store allows {limit}")
    return values


def project_version() -> str:
    match = re.search(r'^ *MARKETING_VERSION: *"(.*)"', (ROOT / "project.yml").read_text(), re.M)
    return match.group(1) if match else sys.exit("No MARKETING_VERSION in project.yml")


def find_app() -> str:
    apps = get(f"/v1/apps?filter[bundleId]={BUNDLE_ID}&fields[apps]=name", "Looking up the app")
    if not apps:
        sys.exit(f"No App Store Connect app for {BUNDLE_ID} yet. Create it once in the website "
                 "(see docs/AppStoreListing.md, \"One-time setup\"), then run this again.")
    return apps[0]["id"]


def editable_version(app_id: str, version: str) -> dict:
    """The iOS App Store version to edit, created (or renamed, if it's still a draft) as needed."""
    versions = get(f"/v1/apps/{app_id}/appStoreVersions?filter[platform]=IOS"
                   "&fields[appStoreVersions]=versionString,appStoreState", "Listing versions")
    for v in versions:
        if v["attributes"]["versionString"] == version:
            if v["attributes"]["appStoreState"] not in EDITABLE:
                sys.exit(f"Version {version} is {v['attributes']['appStoreState']}; bump MARKETING_VERSION for a new one.")
            return v
    drafts = [v for v in versions if v["attributes"]["appStoreState"] in EDITABLE]
    if drafts:
        print(f"Renaming draft version {drafts[0]['attributes']['versionString']} to {version}.")
        return patch("appStoreVersions", drafts[0]["id"], {"versionString": version}, "Renaming the version")["data"]
    print(f"Creating version {version}.")
    return check(*call("POST", "/v1/appStoreVersions", {"data": {
        "type": "appStoreVersions", "attributes": {"platform": "IOS", "versionString": version},
        "relationships": {"app": rel("apps", app_id)}}}), "Creating the version")["data"]


def localization(kind: str, parent_kind: str, parent_id: str, path: str, attributes: dict, what: str) -> str:
    """Updates (or creates) the en-US localization of an appInfo or appStoreVersion."""
    existing = [l for l in get(path, f"Reading {what}") if l["attributes"]["locale"] == LOCALE]
    if existing:
        patch(kind, existing[0]["id"], attributes, f"Updating {what}")
        return existing[0]["id"]
    parent = "appInfo" if parent_kind == "appInfos" else "appStoreVersion"
    body = {"data": {"type": kind, "attributes": {"locale": LOCALE, **attributes},
                     "relationships": {parent: rel(parent_kind, parent_id)}}}
    return check(*call("POST", f"/v1/{kind}", body), f"Adding {what}")["data"]["id"]


# MARK: Commands

def cmd_status():
    app_id = find_app()
    print(f"App {app_id} ({BUNDLE_ID})")
    for v in get(f"/v1/apps/{app_id}/appStoreVersions?fields[appStoreVersions]=versionString,appStoreState,platform", "Listing versions"):
        a = v["attributes"]
        print(f"  version {a['versionString']} ({a['platform']}): {a['appStoreState']}")
    builds = get(f"/v1/builds?filter[app]={app_id}&sort=-uploadedDate&limit=5"
                 "&fields[builds]=version,processingState,uploadedDate", "Listing builds")
    for b in builds:
        a = b["attributes"]
        print(f"  build {a['version']}: {a['processingState']} (uploaded {a['uploadedDate']})")


def set_age_rating(app_info_id: str):
    """4+: every content question None, every yes/no question No."""
    declaration = get(f"/v1/appInfos/{app_info_id}/ageRatingDeclaration", "Reading the age rating")
    frequency = ["alcoholTobaccoOrDrugUseOrReferences", "contests", "gamblingSimulated", "gunsOrOtherWeapons",
                 "horrorOrFearThemes", "matureOrSuggestiveThemes", "medicalOrTreatmentInformation",
                 "profanityOrCrudeHumor", "sexualContentGraphicAndNudity", "sexualContentOrNudity",
                 "violenceCartoonOrFantasy", "violenceRealistic", "violenceRealisticProlongedGraphicOrSadistic"]
    yes_no = ["advertising", "ageAssurance", "gambling", "healthOrWellnessTopics", "lootBox", "messagingAndChat",
              "parentalControls", "unrestrictedWebAccess", "userGeneratedContent"]
    known = declaration["attributes"].keys()
    attributes = {k: "NONE" for k in frequency if k in known} | {k: False for k in yes_no if k in known}
    patch("ageRatingDeclarations", declaration["id"], attributes, "Setting the age rating")


def set_free_everywhere(app_id: str):
    status, body = call("GET", f"/v1/apps/{app_id}/appPriceSchedule")
    has_price = False
    if status == 200 and body.get("data"):
        status, prices = call("GET", f"/v1/appPriceSchedules/{body['data']['id']}/manualPrices?limit=1")
        has_price = status == 200 and bool(prices.get("data"))
    if has_price:
        print("Price already set; leaving it.")
    else:
        points = get(f"/v1/apps/{app_id}/appPricePoints?filter[territory]=USA&limit=200"
                     "&fields[appPricePoints]=customerPrice", "Reading price points")
        free = next(p["id"] for p in points if float(p["attributes"]["customerPrice"]) == 0)
        check(*call("POST", "/v1/appPriceSchedules", {
            "data": {"type": "appPriceSchedules", "relationships": {
                "app": rel("apps", app_id), "baseTerritory": rel("territories", "USA"),
                "manualPrices": {"data": [{"type": "appPrices", "id": "${free}"}]}}},
            "included": [{"type": "appPrices", "id": "${free}", "attributes": {"startDate": None},
                          "relationships": {"appPricePoint": rel("appPricePoints", free)}}]}), "Setting the price to free")
        print("Price: free.")

    status, _ = call("GET", f"/v1/apps/{app_id}/appAvailabilityV2")
    if status == 200:
        print("Availability already set; leaving it.")
        return
    territories = get("/v1/territories?limit=200", "Listing territories")
    check(*call("POST", "/v2/appAvailabilities", {
        "data": {"type": "appAvailabilities", "attributes": {"availableInNewTerritories": True},
                 "relationships": {"app": rel("apps", app_id), "territoryAvailabilities": {
                     "data": [{"type": "territoryAvailabilities", "id": f"${{{t['id']}}}"} for t in territories]}}},
        "included": [{"type": "territoryAvailabilities", "id": f"${{{t['id']}}}", "attributes": {"available": True},
                      "relationships": {"territory": rel("territories", t["id"])}} for t in territories]}),
          "Setting availability")
    print(f"Availability: all {len(territories)} territories.")


def cmd_metadata():
    values = listing()
    app_id = find_app()
    version = editable_version(app_id, project_version())

    infos = get(f"/v1/apps/{app_id}/appInfos?fields[appInfos]=state", "Reading app info")
    info = next((i for i in infos if i["attributes"].get("state") not in ("READY_FOR_DISTRIBUTION", "REPLACED_WITH_NEW_INFO")), infos[0])
    check(*call("PATCH", f"/v1/appInfos/{info['id']}", {"data": {"type": "appInfos", "id": info["id"], "relationships": {
        "primaryCategory": rel("appCategories", values["Primary category"]),
        "secondaryCategory": rel("appCategories", values["Secondary category"])}}}), "Setting categories")
    localization("appInfoLocalizations", "appInfos", info["id"], f"/v1/appInfos/{info['id']}/appInfoLocalizations",
                 {"name": values["Name"], "subtitle": values["Subtitle"],
                  "privacyPolicyUrl": values["Privacy policy URL"]}, "the name, subtitle and privacy policy")
    patch("apps", app_id, {"contentRightsDeclaration": "USES_THIRD_PARTY_CONTENT"}, "Declaring content rights")
    set_age_rating(info["id"])
    print("App info: name, subtitle, categories, privacy policy, content rights, age rating 4+.")

    patch("appStoreVersions", version["id"], {"copyright": values["Copyright"], "releaseType": "AFTER_APPROVAL"},
          "Setting copyright and release type")
    localization("appStoreVersionLocalizations", "appStoreVersions", version["id"],
                 f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations",
                 {"description": values["Description"], "keywords": values["Keywords"],
                  "promotionalText": values["Promotional text"], "supportUrl": values["Support URL"],
                  "marketingUrl": values["Marketing URL"]}, "the description and keywords")
    review = {"notes": values["Review notes"], "demoAccountRequired": False}
    status, body = call("GET", f"/v1/appStoreVersions/{version['id']}/appStoreReviewDetail")
    if status == 200 and body.get("data"):
        patch("appStoreReviewDetails", body["data"]["id"], review, "Updating review notes")
    else:
        check(*call("POST", "/v1/appStoreReviewDetails", {"data": {"type": "appStoreReviewDetails", "attributes": review,
              "relationships": {"appStoreVersion": rel("appStoreVersions", version["id"])}}}), "Adding review notes")
    print(f"Version {version['attributes']['versionString']}: description, keywords, promo text, URLs, copyright, review notes.")
    set_free_everywhere(app_id)


def upload_screenshot(set_id: str, path: pathlib.Path) -> str:
    data = path.read_bytes()
    shot = check(*call("POST", "/v1/appScreenshots", {"data": {"type": "appScreenshots",
                 "attributes": {"fileName": path.name, "fileSize": len(data)},
                 "relationships": {"appScreenshotSet": rel("appScreenshotSets", set_id)}}}), f"Reserving {path.name}")["data"]
    for op in shot["attributes"]["uploadOperations"]:
        request = urllib.request.Request(op["url"], method=op["method"],
                                         data=data[op["offset"]:op["offset"] + op["length"]])
        for header in op.get("requestHeaders", []):
            request.add_header(header["name"], header["value"])
        urllib.request.urlopen(request, timeout=120).read()
    patch("appScreenshots", shot["id"], {"uploaded": True, "sourceFileChecksum": hashlib.md5(data).hexdigest()},
          f"Committing {path.name}")
    return shot["id"]


def cmd_screenshots():
    files = [ROOT / f"docs/screenshots/{name}.png" for name in SCREENSHOTS]
    missing = [str(f) for f in files if not f.exists()]
    if missing:
        sys.exit("Missing screenshots: " + ", ".join(missing))
    app_id = find_app()
    version = editable_version(app_id, project_version())
    loc_id = localization("appStoreVersionLocalizations", "appStoreVersions", version["id"],
                          f"/v1/appStoreVersions/{version['id']}/appStoreVersionLocalizations", {}, "the version listing")
    sets = get(f"/v1/appStoreVersionLocalizations/{loc_id}/appScreenshotSets", "Listing screenshot sets")
    shot_set = next((s for s in sets if s["attributes"]["screenshotDisplayType"] == SCREENSHOT_TYPE), None)
    if shot_set is None:
        shot_set = check(*call("POST", "/v1/appScreenshotSets", {"data": {"type": "appScreenshotSets",
                         "attributes": {"screenshotDisplayType": SCREENSHOT_TYPE},
                         "relationships": {"appStoreVersionLocalization": rel("appStoreVersionLocalizations", loc_id)}}}),
                         "Creating the screenshot set")["data"]
    for old in get(f"/v1/appScreenshotSets/{shot_set['id']}/appScreenshots", "Listing old screenshots"):
        check(*call("DELETE", f"/v1/appScreenshots/{old['id']}"), "Removing an old screenshot")
    ids = []
    for f in files:
        ids.append(upload_screenshot(shot_set["id"], f))
        print(f"Uploaded {f.name}")
    check(*call("PATCH", f"/v1/appScreenshotSets/{shot_set['id']}/relationships/appScreenshots",
                {"data": [{"type": "appScreenshots", "id": i} for i in ids]}), "Ordering screenshots")
    deadline = time.time() + 300
    while time.time() < deadline:
        shots = get(f"/v1/appScreenshotSets/{shot_set['id']}/appScreenshots?fields[appScreenshots]=assetDeliveryState",
                    "Checking screenshots")
        states = [s["attributes"]["assetDeliveryState"]["state"] for s in shots]
        if all(s == "COMPLETE" for s in states):
            print(f"{len(shots)} screenshots processed.")
            return
        if "FAILED" in states:
            errors = [s["attributes"]["assetDeliveryState"].get("errors") for s in shots]
            sys.exit(f"A screenshot failed processing: {errors}")
        time.sleep(5)
    print("Screenshots uploaded; App Store Connect is still processing them.")


def wait_for_build(app_id: str, build: str, timeout=45 * 60) -> str:
    deadline = time.time() + timeout
    while True:
        builds = get(f"/v1/builds?filter[app]={app_id}&filter[version]={build}&fields[builds]=processingState",
                     "Looking up the build")
        state = builds[0]["attributes"]["processingState"] if builds else "NOT_YET_LISTED"
        if state == "VALID":
            return builds[0]["id"]
        if state in ("FAILED", "INVALID"):
            sys.exit(f"Build {build} failed processing ({state})")
        if time.time() > deadline:
            sys.exit(f"Build {build} is still {state} after {timeout // 60} minutes; run this again later")
        print(f"Build {build}: {state}, waiting…", flush=True)
        time.sleep(30)


def cmd_submit(build: str):
    app_id = find_app()
    version = editable_version(app_id, project_version())
    build_id = wait_for_build(app_id, build)
    check(*call("PATCH", f"/v1/appStoreVersions/{version['id']}/relationships/build", rel("builds", build_id)),
          "Attaching the build")
    submissions = get(f"/v1/reviewSubmissions?filter[app]={app_id}&filter[platform]=IOS"
                      "&filter[state]=READY_FOR_REVIEW,UNRESOLVED_ISSUES", "Looking for an open submission")
    submission = submissions[0] if submissions else check(*call("POST", "/v1/reviewSubmissions", {"data": {
        "type": "reviewSubmissions", "attributes": {"platform": "IOS"},
        "relationships": {"app": rel("apps", app_id)}}}), "Creating the review submission")["data"]
    status, body = call("POST", "/v1/reviewSubmissionItems", {"data": {"type": "reviewSubmissionItems", "relationships": {
        "reviewSubmission": rel("reviewSubmissions", submission["id"]),
        "appStoreVersion": rel("appStoreVersions", version["id"])}}})
    if status != 409:
        check(status, body, "Adding the version to the submission")
    result = patch("reviewSubmissions", submission["id"], {"submitted": True}, "Submitting for review")
    print(f"Submitted {version['attributes']['versionString']} with build {build}: {result['data']['attributes']['state']}.")
    print("It goes live automatically once Apple approves it.")


def main():
    commands = {"status": cmd_status, "metadata": cmd_metadata, "screenshots": cmd_screenshots}
    if len(sys.argv) >= 2 and sys.argv[1] in commands and len(sys.argv) == 2:
        load_env()
        commands[sys.argv[1]]()
    elif len(sys.argv) == 3 and sys.argv[1] == "submit":
        load_env()
        cmd_submit(sys.argv[2])
    else:
        sys.exit(__doc__)


if __name__ == "__main__":
    main()
