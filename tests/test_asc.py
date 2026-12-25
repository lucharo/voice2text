"""ios/tools/asc.py release: each state App Store Connect can be in makes the right calls, and only those.

The App Store Connect API is the one thing faked: FakeConnect answers GETs from its state and records every write.
"""
import importlib.util
import io
import re
import tempfile
import unittest
from contextlib import redirect_stdout
from pathlib import Path
from unittest import mock

spec = importlib.util.spec_from_file_location("asc", Path(__file__).resolve().parents[1] / "ios/tools/asc.py")
asc = importlib.util.module_from_spec(spec)
spec.loader.exec_module(asc)

APP = asc.APP_ID


def version(id: str, string: str, state: str, release: str = "AFTER_APPROVAL") -> dict:
    return {"type": "appStoreVersions", "id": id, "attributes": {
        "versionString": string, "appVersionState": state, "releaseType": release, "copyright": "2026 L"}}


def build(id: str, number: str, state: str = "VALID") -> dict:
    return {"type": "builds", "id": id, "attributes": {
        "version": number, "processingState": state, "expired": False, "uploadedDate": "2026-11-07"}}


class FakeConnect:
    """Enough of App Store Connect for `release`: a listing that is complete unless a test empties part of it."""

    def __init__(self, versions, builds, attached=None, submissions=(), items=None, whats_new=""):
        self.versions = versions
        self.builds = builds  # {version string: [builds, newest first]}
        self.attached = attached or {}  # {App Store version id: build}
        self.submissions = list(submissions)
        self.items = items or {}  # {submission id: [App Store version ids]}
        self.whats_new = whats_new
        self.description = "d"
        self.screenshots = {"APP_IPHONE_67": 3, "APP_IPAD_PRO_3GEN_129": 2}
        self.category = {"id": "PRODUCTIVITY"}
        self.item_state = "READY_FOR_REVIEW"  # of every review submission item
        self.failing = {}  # {path: HTTP status, or (status, body)} for GETs that fail
        self.rating = {"gambling": False, "kidsAgeBand": None}  # the age rating declaration's attributes
        self.writes = []
        self.bodies = {}  # {(method, path): the last body written there}

    def __call__(self, method, path, params=None, body=None):
        if method != "GET":
            self.writes.append((method, path))
            self.bodies[(method, path)] = body
            if path == "reviewSubmissions":
                return {"data": {"id": "new-sub", "attributes": {"state": "READY_FOR_REVIEW"}}}
            if path == "appStoreVersions":
                return {"data": version("new-ver", body["data"]["attributes"]["versionString"],
                                        "PREPARE_FOR_SUBMISSION")}
            return {}
        params = params or {}
        if path in self.failing:
            status, body = self.failing[path] if isinstance(self.failing[path], tuple) else (self.failing[path], "")
            raise asc.ApiError(method, path, status, body)
        if path == "builds":
            found = self.builds.get(params["filter[preReleaseVersion.version]"], [])
            if "filter[version]" in params:
                found = [b for b in found if b["attributes"]["version"] == params["filter[version]"]]
            else:
                found = [b for b in found if b["attributes"]["processingState"] == "VALID"]
            return {"data": found[:1]}
        if path == f"apps/{APP}/appStoreVersions":
            return {"data": self.versions}
        if m := re.fullmatch(r"appStoreVersions/(.+)/build", path):
            return {"data": self.attached.get(m[1])}
        if re.fullmatch(r"appStoreVersions/.+/appStoreVersionLocalizations", path):
            return {"data": [{"id": "loc", "attributes": {
                "locale": "en-GB", "description": self.description, "keywords": "k", "supportUrl": "u",
                "whatsNew": self.whats_new}}]}
        if path == "appStoreVersionLocalizations/loc/appScreenshotSets":
            return {"data": [{"id": kind, "attributes": {"screenshotDisplayType": kind}} for kind in self.screenshots]}
        if m := re.fullmatch(r"appScreenshotSets/(.+)/appScreenshots", path):
            return {"data": [{}] * self.screenshots[m[1]]}
        if re.fullmatch(r"appStoreVersions/.+/appStoreReviewDetail", path):
            return {"data": {"attributes": {"contactFirstName": "L", "contactLastName": "C",
                                            "contactPhone": "1", "contactEmail": "e"}}}
        if path == f"apps/{APP}":
            return {"data": {"attributes": {"contentRightsDeclaration": "USES_THIRD_PARTY_CONTENT"}}}
        if path == f"apps/{APP}/appInfos":
            return {"data": [{"id": "info", "attributes": {"state": "PREPARE_FOR_SUBMISSION"}}]}
        if path == "appInfos/info/appInfoLocalizations":
            return {"data": [{"attributes": {"locale": "en-GB", "name": "v2t", "privacyPolicyUrl": "p"}}]}
        if path == "appInfos/info/primaryCategory":
            return {"data": self.category}
        if path == "appInfos/info/ageRatingDeclaration":
            return {"data": {"attributes": self.rating}}
        if path in (f"apps/{APP}/appPriceSchedule", f"apps/{APP}/appAvailabilityV2"):
            return {"data": {"id": APP}}
        if path == "reviewSubmissions":
            wanted = params["filter[state]"].split(",")
            return {"data": [s for s in self.submissions if s["attributes"]["state"] in wanted]}
        if m := re.fullmatch(r"reviewSubmissions/(.+)/items", path):
            return {"data": [{"id": f"item-{v}", "attributes": {"state": self.item_state},
                              "relationships": {"appStoreVersion": {"data": {"id": v}}}}
                             for v in self.items.get(m[1], [])]}
        if m := re.fullmatch(r"reviewSubmissions/(.+)", path):
            return {"data": {"attributes": {"state": "WAITING_FOR_REVIEW"}}}
        raise AssertionError(f"unexpected GET {path}")


def submission(id: str, state: str) -> dict:
    return {"id": id, "attributes": {"state": state}}


class Release(unittest.TestCase):
    def run_release(self, fake: FakeConnect, tag="ios-v1.0", whats_new="", dry_run=False, descriptions=None) -> str:
        """`descriptions`: {file name: text} of the listing's description files; none unless a test gives some."""
        out = io.StringIO()
        with tempfile.TemporaryDirectory() as folder, mock.patch.object(asc, "call", fake), redirect_stdout(out):
            for name, text in (descriptions or {}).items():
                (Path(folder) / name).write_text(text)
            asc.Release(tag, whats_new, dry_run, Path(folder)).run()
        return out.getvalue()

    def test_first_release_attaches_the_newest_build_and_submits(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})

        self.run_release(fake)

        self.assertEqual(fake.writes, [
            ("PATCH", "appStoreVersions/v1/relationships/build"),
            ("POST", "reviewSubmissions"),
            ("POST", "reviewSubmissionItems"),
            ("PATCH", "reviewSubmissions/new-sub"),
        ])

    def test_unpinned_tag_attaches_the_newest_build_and_submits_it(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")],
                           {"1.0": [build("b113", "113"), build("b112", "112")]})

        self.run_release(fake)

        self.assertEqual(fake.bodies[("PATCH", "appStoreVersions/v1/relationships/build")],
                         {"data": {"type": "builds", "id": "b113"}})
        self.assertEqual(fake.bodies[("PATCH", "reviewSubmissions/new-sub")],
                         {"data": {"type": "reviewSubmissions", "id": "new-sub", "attributes": {"submitted": True}}})

    def test_pinned_tag_attaches_the_older_build_it_names(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")],
                           {"1.0": [build("b113", "113"), build("b112", "112")]})

        self.run_release(fake, tag="ios-v1.0-112")

        self.assertEqual(fake.bodies[("PATCH", "appStoreVersions/v1/relationships/build")],
                         {"data": {"type": "builds", "id": "b112"}})

    def test_manual_release_type_is_switched_to_after_approval(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION", release="MANUAL")],
                           {"1.0": [build("b113", "113")]}, attached={"v1": build("b113", "113")},
                           submissions=[submission("s1", "READY_FOR_REVIEW")], items={"s1": ["v1"]})

        self.run_release(fake)

        self.assertEqual(fake.writes, [("PATCH", "appStoreVersions/v1"), ("PATCH", "reviewSubmissions/s1")])

    def test_rerun_after_submission_changes_nothing(self):
        fake = FakeConnect([version("v1", "1.0", "WAITING_FOR_REVIEW")], {"1.0": [build("b113", "113")]},
                           attached={"v1": build("b113", "113")})

        out = self.run_release(fake)

        self.assertEqual(fake.writes, [])
        self.assertIn("nothing to do: version 1.0 is already WAITING_FOR_REVIEW with build 113", out)

    def test_rerun_of_a_released_first_version_needs_no_build_or_message(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE")], {}, attached={"v1": build("b113", "113")})

        out = self.run_release(fake)

        self.assertEqual(fake.writes, [])
        self.assertIn("nothing to do: version 1.0 is already READY_FOR_SALE with build 113", out)

    def test_pinned_build_differing_from_the_one_in_review_stops(self):
        fake = FakeConnect([version("v1", "1.0", "IN_REVIEW")],
                           {"1.0": [build("b113", "113"), build("b112", "112")]},
                           attached={"v1": build("b113", "113")})

        with self.assertRaisesRegex(SystemExit, "already IN_REVIEW with build 113, not 112"):
            self.run_release(fake, tag="ios-v1.0-112")
        self.assertEqual(fake.writes, [])

    def test_draft_left_by_a_failed_run_is_reused(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_REVIEW")], {"1.0": [build("b113", "113")]},
                           attached={"v1": build("b113", "113")},
                           submissions=[submission("s1", "READY_FOR_REVIEW")], items={"s1": ["v1"]})

        self.run_release(fake)

        self.assertEqual(fake.writes, [("PATCH", "reviewSubmissions/s1")])

    def test_empty_draft_gets_the_version_added(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]},
                           attached={"v1": build("b113", "113")}, submissions=[submission("s1", "READY_FOR_REVIEW")])

        self.run_release(fake)

        self.assertEqual(fake.writes, [("POST", "reviewSubmissionItems"), ("PATCH", "reviewSubmissions/s1")])

    def test_rejected_submission_is_resubmitted_with_the_new_build(self):
        fake = FakeConnect([version("v1", "1.0", "REJECTED")], {"1.0": [build("b114", "114")]},
                           attached={"v1": build("b113", "113")},
                           submissions=[submission("s1", "UNRESOLVED_ISSUES")], items={"s1": ["v1"]})
        fake.item_state = "REJECTED"

        self.run_release(fake)

        self.assertEqual(fake.writes, [("PATCH", "appStoreVersions/v1/relationships/build"),
                                       ("PATCH", "reviewSubmissionItems/item-v1"), ("PATCH", "reviewSubmissions/s1")])
        self.assertEqual(fake.bodies[("PATCH", "reviewSubmissionItems/item-v1")], {"data": {
            "type": "reviewSubmissionItems", "id": "item-v1", "attributes": {"resolved": True}}})

    def test_another_submission_in_review_stops_before_submitting(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]},
                           attached={"v1": build("b113", "113")}, submissions=[submission("s9", "IN_REVIEW")])

        with self.assertRaisesRegex(SystemExit, "another submission .s9. is IN_REVIEW"):
            self.run_release(fake)
        self.assertEqual(fake.writes, [])

    def test_update_without_whats_new_stops_before_any_change(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE"), version("v2", "1.1", "PREPARE_FOR_SUBMISSION")],
                           {"1.1": [build("b120", "120")]})

        with self.assertRaisesRegex(SystemExit, "needs \"What's New\""):
            self.run_release(fake, tag="ios-v1.1")
        self.assertEqual(fake.writes, [])

    def test_update_sets_whats_new(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE"), version("v2", "1.1", "PREPARE_FOR_SUBMISSION")],
                           {"1.1": [build("b120", "120")]}, attached={"v2": build("b120", "120")})

        self.run_release(fake, tag="ios-v1.1", whats_new="Fixes the mic key\n")

        self.assertEqual(fake.writes, [("PATCH", "appStoreVersionLocalizations/loc"), ("POST", "reviewSubmissions"),
                                       ("POST", "reviewSubmissionItems"), ("PATCH", "reviewSubmissions/new-sub")])

    def test_draft_version_with_another_number_is_renamed(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE"), version("v2", "1.1", "PREPARE_FOR_SUBMISSION")],
                           {"1.2": [build("b130", "130")]}, attached={"v2": build("b130", "130")},
                           whats_new="New")

        self.run_release(fake, tag="ios-v1.2", whats_new="New")

        self.assertEqual(fake.writes[0], ("PATCH", "appStoreVersions/v2"))

    def test_no_draft_version_creates_one(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE")], {"1.1": [build("b120", "120")]},
                           whats_new="New")

        self.run_release(fake, tag="ios-v1.1", whats_new="New")

        self.assertEqual(fake.writes[:2], [("POST", "appStoreVersions"),
                                           ("PATCH", "appStoreVersions/new-ver/relationships/build")])

    def test_pinned_build_still_processing_stops(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")],
                           {"1.0": [build("b114", "114", state="PROCESSING")]})

        with self.assertRaisesRegex(SystemExit, "build 114 is PROCESSING"):
            self.run_release(fake, tag="ios-v1.0-114")
        self.assertEqual(fake.writes, [])

    def test_no_build_of_the_version_stops(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {})

        with self.assertRaisesRegex(SystemExit, "no processed build of version 1.0"):
            self.run_release(fake)

    def test_tag_of_the_wrong_shape_stops(self):
        with self.assertRaisesRegex(SystemExit, "is not ios-v<version>"):
            asc.Release("v1.0", "", dry_run=False)

    def test_dry_run_writes_nothing_and_passes_on_a_complete_listing(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})

        out = self.run_release(fake, dry_run=True)

        self.assertEqual(fake.writes, [])
        self.assertIn("would attach build 113", out)
        self.assertIn("would open a review submission", out)

    def described(self, **options) -> FakeConnect:
        """Releases 1.1 with every other part of the listing in place, so the description is the only change left."""
        fake = FakeConnect([version("v1", "1.1", "PREPARE_FOR_SUBMISSION"), version("v0", "1.0", "READY_FOR_SALE")],
                           {"1.1": [build("b113", "113")]}, attached={"v1": build("b113", "113")},
                           submissions=[submission("s1", "READY_FOR_REVIEW")], items={"s1": ["v1"]}, whats_new="New")
        fake.description = options.pop("listed", "d")
        fake.out = self.run_release(fake, tag="ios-v1.1", whats_new="New", **options)
        return fake

    def test_description_is_written_from_its_file_before_the_submission(self):
        fake = self.described(descriptions={"description.en-GB.txt": "A keyboard you can talk to.\n"})

        self.assertEqual(fake.writes, [("PATCH", "appStoreVersionLocalizations/loc"), ("PATCH", "reviewSubmissions/s1")])
        self.assertEqual(fake.bodies[("PATCH", "appStoreVersionLocalizations/loc")], {"data": {
            "type": "appStoreVersionLocalizations", "id": "loc",
            "attributes": {"description": "A keyboard you can talk to."}}})

    def test_description_already_listed_is_not_written_again(self):
        fake = self.described(listed="Same text", descriptions={"description.en-GB.txt": "Same text\n"})

        self.assertEqual(fake.writes, [("PATCH", "reviewSubmissions/s1")])

    def test_language_without_a_description_file_keeps_its_text(self):
        fake = self.described(descriptions={"description.es-ES.txt": "Un teclado"})

        self.assertEqual(fake.writes, [("PATCH", "reviewSubmissions/s1")])

    def test_dry_run_says_it_would_set_the_description_and_writes_nothing(self):
        fake = self.described(descriptions={"description.en-GB.txt": "Other"}, dry_run=True)

        self.assertEqual(fake.writes, [])
        self.assertIn("would set the description (en-GB)", fake.out)

    def test_an_empty_description_with_a_file_is_not_reported_missing(self):
        fake = self.described(listed="", descriptions={"description.en-GB.txt": "Text"}, dry_run=True)

        self.assertIn("dry run: the listing has everything the API can check", fake.out)

    def test_the_repos_description_is_what_a_release_reads_and_fits_apples_limit(self):
        text = (asc.Release("ios-v1.1", "New", False).descriptions / "description.en-GB.txt").read_text().strip()

        self.assertTrue(0 < len(text) <= 4000, len(text))

    def test_dry_run_of_an_update_reports_the_missing_message_and_still_checks_the_listing(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE"), version("v2", "1.1", "PREPARE_FOR_SUBMISSION")],
                           {"1.1": [build("b120", "120")]})
        fake.screenshots = {"APP_IPHONE_67": 3}

        with self.assertRaises(SystemExit) as stop:
            self.run_release(fake, tag="ios-v1.1", dry_run=True)

        self.assertEqual(str(stop.exception), "missing before App Review can take it:\n"
                         "  - What's New: the tag's message, which a dry run does not have\n"
                         "  - iPad 13-inch screenshots (en-GB)")
        self.assertEqual(fake.writes, [])

    def test_dry_run_without_a_draft_version_still_checks_the_app_wide_listing(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE")], {"1.1": [build("b120", "120")]})
        fake.category = None

        with self.assertRaises(SystemExit) as stop:
            self.run_release(fake, tag="ios-v1.1", whats_new="New", dry_run=True)

        self.assertEqual(str(stop.exception), "missing before App Review can take it:\n  - primary category")
        self.assertEqual(fake.writes, [])

    def test_unreadable_price_is_reported_not_a_crash(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})
        fake.failing = {f"apps/{APP}/appPriceSchedule": 503}

        with self.assertRaises(SystemExit) as stop:
            self.run_release(fake, dry_run=True)

        self.assertEqual(str(stop.exception), "missing before App Review can take it:\n  - price (HTTP 503)")

    # What App Store Connect answered the testflight environment's upload key on 12 Nov (#132).
    FORBIDDEN = '{"errors": [{"status": "403", "code": "FORBIDDEN_ERROR", ' \
                '"detail": "The API key in use does not allow this request"}]}'

    def test_key_that_cannot_create_a_version_stops_a_real_run_before_any_change(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE")], {"1.1": [build("b127", "127")]})
        fake.failing = {f"apps/{APP}/appPriceSchedule": (403, self.FORBIDDEN)}

        with mock.patch.dict(asc.os.environ, {"ASC_KEY_ID": "UPLOADKEY"}), \
                self.assertRaises(SystemExit) as stop:
            self.run_release(fake, tag="ios-v1.1-127", whats_new="New")

        self.assertEqual(str(stop.exception),
                         "the App Store Connect key UPLOADKEY cannot create an App Store version (App Store Connect "
                         "refuses it the app's price: FORBIDDEN_ERROR); release with an App Manager or Admin key, "
                         "which appstore.yml reads from ASC_RELEASE_KEY_ID and ASC_RELEASE_KEY_P8")
        self.assertEqual(fake.writes, [])

    def test_key_that_cannot_create_a_version_stops_a_dry_run_with_the_same_sentence(self):
        fake = FakeConnect([version("v1", "1.0", "READY_FOR_SALE")], {"1.1": [build("b127", "127")]})
        fake.failing = {f"apps/{APP}/appPriceSchedule": (403, self.FORBIDDEN),
                        f"apps/{APP}/appAvailabilityV2": (403, self.FORBIDDEN)}

        with mock.patch.dict(asc.os.environ, {"ASC_KEY_ID": "UPLOADKEY"}), \
                self.assertRaises(SystemExit) as stop:
            self.run_release(fake, tag="ios-v1.1-127", whats_new="New", dry_run=True)

        self.assertTrue(str(stop.exception).startswith("the App Store Connect key UPLOADKEY cannot create"),
                        str(stop.exception))

    def test_age_rating_questions_apple_accepted_unanswered_are_not_missing(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})
        fake.rating = {"gambling": False, "kidsAgeBand": None, "socialMediaAgeRestricted": None,
                       "gracRatingClassificationNumber": None}

        out = self.run_release(fake, dry_run=True)

        self.assertIn("dry run: the listing has everything the API can check", out)

    def test_an_unanswered_age_rating_question_is_still_missing(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})
        fake.rating = {"gambling": None, "socialMediaAgeRestricted": None}

        with self.assertRaises(SystemExit) as stop:
            self.run_release(fake, dry_run=True)

        self.assertEqual(str(stop.exception), "missing before App Review can take it:\n"
                         "  - age rating (unanswered: gambling)")

    def test_dry_run_fails_listing_the_missing_screenshots(self):
        fake = FakeConnect([version("v1", "1.0", "PREPARE_FOR_SUBMISSION")], {"1.0": [build("b113", "113")]})
        fake.screenshots = {"APP_IPHONE_67": 3}

        with self.assertRaises(SystemExit) as stop:
            self.run_release(fake, dry_run=True)

        self.assertEqual(str(stop.exception),
                         "missing before App Review can take it:\n  - iPad 13-inch screenshots (en-GB)")
        self.assertEqual(fake.writes, [])


class WaitForBuild(unittest.TestCase):
    def wait(self, responses: list) -> str:
        def fake_call(method, path, params=None, body=None):
            response = responses.pop(0)
            if isinstance(response, Exception):
                raise response
            return {"data": response}

        out = io.StringIO()
        with mock.patch.object(asc, "call", fake_call), mock.patch.object(asc.time, "sleep"), redirect_stdout(out):
            asc.wait_for_build("113")
        return out.getvalue()

    def test_server_error_is_retried_until_the_build_is_valid(self):
        out = self.wait([asc.ApiError("GET", "builds", 503, "{}"), [build("b113", "113")]])

        self.assertIn("build 113: GET builds: HTTP 503", out)
        self.assertIn("build 113 is processed and ready for TestFlight", out)

    def wait_on_a_clock(self, listed_after_minutes: float | None) -> float:
        """Apple lists the build as VALID after `listed_after_minutes` (never if None); returns minutes waited."""
        clock = [0.0]

        def fake_call(method, path, params=None, body=None):
            listed = listed_after_minutes is not None and clock[0] >= listed_after_minutes * 60
            return {"data": [build("b126", "126")] if listed else []}

        def sleep(seconds):
            clock[0] += seconds

        with mock.patch.object(asc, "call", fake_call), mock.patch.object(asc.time, "sleep", sleep), \
                mock.patch.object(asc.time, "monotonic", lambda: clock[0]), redirect_stdout(io.StringIO()):
            try:
                asc.wait_for_build("126")
            finally:
                self.waited = clock[0] / 60
        return self.waited

    def test_a_build_apple_lists_after_45_minutes_passes(self):
        # build 126 (run 43292640253) was unlisted at 30.4 minutes and listed by 44.8
        waited = self.wait_on_a_clock(listed_after_minutes=45)

        self.assertGreaterEqual(waited, 45)

    def test_a_build_still_unlisted_at_the_limit_says_to_rerun_the_job(self):
        with self.assertRaises(SystemExit) as stop:
            self.wait_on_a_clock(listed_after_minutes=None)

        self.assertEqual(str(stop.exception),
                         "build 126 is still 'not listed yet' after 60 minutes. Apple is slow or refused it: "
                         "re-run this failed job (Re-run failed jobs), which waits again without a new upload. If "
                         "it is still not listed, App Store Connect's TestFlight tab, or any email from Apple about "
                         "build 126, says whether Apple refused it.")
        self.assertGreaterEqual(self.waited, 60)

    def test_refused_key_fails_at_once(self):
        responses = [asc.ApiError("GET", "builds", 401, "{}"), [build("b113", "113")]]

        with self.assertRaises(asc.ApiError):
            self.wait(responses)
        self.assertEqual(len(responses), 1)


if __name__ == "__main__":
    unittest.main()
