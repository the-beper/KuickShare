"""Who holds which secret, token and permission in release.yml, and where its pins come from.

No YAML parser: the workflow keeps a fixed layout (jobs at 2 spaces, their keys at 4, steps at 6, step keys at 8) and the
parser below refuses anything else, so a change of layout fails here instead of passing unseen.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")

JOBS = [
    "validate", "ci-gate", "build-appimage", "build-tarball", "build-flatpak", "verify", "prepare-flatpak",
    "check-flatpak", "sign-flatpak", "finish-flatpak", "publish",
]
SIGN_JOB = "sign-flatpak"
SIGN_STEP = "Sign the Flatpak repository"
SECRET = "FLATPAK_GPG_PRIVATE_KEY"
GH_TOKEN_JOBS = ("ci-gate", "prepare-flatpak", "publish")
WRITE_JOB = "publish"
PUSH_ONLY = "github.event_name == 'push'"
MANUAL_ONLY = "github.event_name == 'workflow_dispatch'"
CONCURRENCY_GROUPS = {"release", "release-candidate", "release-build-only"}

# The variable each job reads a pin from and the output it comes from: a pin read from the wrong job pins nothing.
EXPECT_SOURCES = {
    "KUICKSHARE_EXPECT_VERSION": "needs.validate.outputs.version",
    "EXPECT_SHA256_APPIMAGE": "needs.build-appimage.outputs.appimage_sha256",
    "EXPECT_SHA256_ZSYNC": "needs.build-appimage.outputs.zsync_sha256",
    "EXPECT_SHA256_TARBALL": "needs.build-tarball.outputs.tarball_sha256",
    "EXPECT_SHA256_FLATPAK": "needs.build-flatpak.outputs.flatpak_sha256",
    "EXPECT_COMMITS_SHA256": "needs.build-flatpak.outputs.commits_sha256",
    "EXPECT_REFS_SHA256": "needs.build-flatpak.outputs.refs_sha256",
    "EXPECT_PREPARED_SHA256": "needs.prepare-flatpak.outputs.prepared_sha256",
    "EXPECT_SIGNLIST_SHA256": "needs.prepare-flatpak.outputs.signlist_sha256",
    "EXPECT_HEADS_SHA256": "needs.prepare-flatpak.outputs.heads_sha256",
    "EXPECT_BASE_SHA": "needs.prepare-flatpak.outputs.base_sha",
    "EXPECT_CHECKED_SHA256": "needs.check-flatpak.outputs.checked_sha256",
    "EXPECT_SIGNED_SHA256": "needs.sign-flatpak.outputs.signed_sha256",
    "EXPECT_SUMS_SHA256": "needs.verify.outputs.sums_sha256",
    "EXPECT_SITE_SHA256": "needs.finish-flatpak.outputs.site_sha256",
}

# Every way the token of the workflow can be named.
TOKENS = re.compile(r"\bGH_TOKEN\b|\bGITHUB_TOKEN\b|\bgithub\.token\b|\bgithub\[\s*['\"]token['\"]\s*\]")
SECRETS = re.compile(r"\bsecrets\b")
CHECKOUT = re.compile(r"actions/checkout")
PINNED_CHECKOUT = re.compile(r"^\s+uses: actions/checkout@[0-9a-f]{40}(?: #.*)?$", re.M)


class WorkflowParseError(AssertionError):
    """The workflow is laid out in a way this test does not read."""


def without_comments(text: str) -> str:
    return "\n".join(line for line in text.splitlines() if not line.lstrip().startswith("#"))


def jobs_section(workflow: str) -> str:
    heads = list(re.finditer(r"^jobs:[ \t]*$", workflow, flags=re.M))
    if len(heads) != 1:
        raise WorkflowParseError(f"expected one `jobs:` line at the top level, found {len(heads)}")
    return without_comments(workflow[heads[0].end():]).strip("\n")


def split_jobs(workflow: str) -> dict[str, str]:
    """The text of each job of the jobs: section (comments removed), keyed by job id, in file order."""
    section = jobs_section(workflow)
    for number, line in enumerate(section.splitlines(), 1):
        if "\t" in line:
            raise WorkflowParseError(f"a tab in line {number} of jobs: {line!r}")
        indent = len(line) - len(line.lstrip(" "))
        if line.strip() and indent < 4 and not re.fullmatch(r"  [a-z][a-z0-9-]*:", line):
            raise WorkflowParseError(f"line {number} of jobs: is neither a job (2 spaces, a lowercase id and a colon) nor inside one: {line!r}")
    parts = re.split(r"^  ([a-z][a-z0-9-]*):\n", section + "\n", flags=re.M)
    if parts[0].strip():
        raise WorkflowParseError(f"text before the first job: {parts[0]!r}")
    names, bodies = parts[1::2], parts[2::2]
    if not names:
        raise WorkflowParseError("no job found")
    if len(set(names)) != len(names):
        raise WorkflowParseError(f"a job id is used twice: {names}")
    jobs = dict(zip(names, bodies))
    for name, job in jobs.items():
        if not re.search(r"^    steps:\n      - ", job, flags=re.M):
            raise WorkflowParseError(f"job {name} has no `steps:` list at 4 spaces with its items at 6")
    return jobs


def header_of(job: str) -> str:
    """The keys of a job before its steps."""
    return re.split(r"^    steps:\n", job, maxsplit=1, flags=re.M)[0]


def steps_of(job: str) -> list[str]:
    """The steps of a job, each without its leading `- `."""
    body = re.split(r"^    steps:\n", job, maxsplit=1, flags=re.M)[1]
    for line in body.splitlines():
        if line.strip() and not line.startswith("      "):
            raise WorkflowParseError(f"a line after `steps:` that is not in the list: {line!r}")
    parts = re.split(r"^      - ", body, flags=re.M)
    if parts[0].strip():
        raise WorkflowParseError(f"text before the first step: {parts[0]!r}")
    return parts[1:]


def block(text: str, key: str, indent: int) -> dict[str, str]:
    """The `name: value` lines of the mapping under `key:` that sits at `indent` spaces in text; empty when there is none."""
    pad = " " * indent
    found = re.search(rf"^{pad}{re.escape(key)}:\n((?:{pad}  .*\n|\n)+)", text, flags=re.M)
    if found is None:
        return {}
    return dict(re.findall(rf"^{pad}  ([A-Za-z_][A-Za-z0-9_-]*): (.*)$", found.group(1), flags=re.M))


def key_of(job: str, key: str) -> str | None:
    found = re.search(rf"^    {re.escape(key)}:(?: (.*))?$", header_of(job), flags=re.M)
    return None if found is None else (found.group(1) or "")


def permissions_of(job: str) -> dict[str, str]:
    value = key_of(job, "permissions")
    if value is None:
        raise WorkflowParseError("a job without permissions")
    if value == "{}":
        return {}
    if value:
        raise WorkflowParseError(f"permissions in a form this test does not read: {value!r}")
    return block(header_of(job), "permissions", 4)


def needs_of(job: str) -> list[str]:
    value = key_of(job, "needs")
    if value is None:
        return []
    found = re.fullmatch(r"\[?([a-z0-9, -]+)\]?", value)
    if found is None:
        raise WorkflowParseError(f"needs in a form this test does not read: {value!r}")
    return [name.strip() for name in found.group(1).split(",")]


def outputs_of(job: str) -> set[str]:
    return set(block(header_of(job), "outputs", 4))


def normalised(step: str) -> str:
    """A step with its first key indented like the others, so that `- uses:` and `- name:` read alike."""
    return "        " + step.rstrip("\n") + "\n"


def step_env(step: str) -> dict[str, str]:
    return block(normalised(step), "env", 8)


def step_with(step: str) -> dict[str, str]:
    return block(normalised(step), "with", 8)


def step_name(step: str) -> str | None:
    found = re.search(r"^        name: (.*)$", normalised(step), flags=re.M)
    return found.group(1) if found else None


def step_if(step: str) -> str | None:
    found = re.search(r"^        if: (.*)$", normalised(step), flags=re.M)
    return found.group(1) if found else None


def step_run(step: str) -> str:
    found = re.search(r"^        run: (.*(?:\n          .*|\n)*)", normalised(step), flags=re.M)
    return found.group(1) if found else ""


class ParserRefusals(unittest.TestCase):
    """A layout the parser does not read is an error, never a job silently left out."""

    GOOD = "name: x\njobs:\n  a:\n    permissions: {}\n    steps:\n      - run: true\n"

    def test_a_good_workflow_is_read(self) -> None:
        self.assertEqual(list(split_jobs(self.GOOD)), ["a"])

    def test_refused_layouts(self) -> None:
        cases = {
            "a tab": self.GOOD + "\tkey: value\n",
            "a key at 2 spaces that is no job": self.GOOD + "  Not_A_Job: 1\n",
            "a top-level key after the jobs": self.GOOD + "other: 1\n",
            "a job id with an underscore": self.GOOD.replace("  a:\n", "  a_b:\n"),
            "a duplicate job": self.GOOD + "  a:\n    steps:\n      - run: true\n",
            "a job without steps": self.GOOD + "  b:\n    runs-on: x\n",
            "steps indented by 2": self.GOOD.replace("    steps:\n      - run", "    steps:\n    - run"),
            "no jobs": "name: x\n",
            "two jobs sections": self.GOOD + "jobs:\n",
        }
        for name, workflow in cases.items():
            with self.subTest(name):
                with self.assertRaises(WorkflowParseError):
                    split_jobs(workflow)

    def test_a_comment_between_jobs_is_ignored(self) -> None:
        workflow = self.GOOD + "\n  # about b\n  b:\n    steps:\n      - run: true\n"
        self.assertEqual(list(split_jobs(workflow)), ["a", "b"])

    def test_forms_of_permissions_and_needs(self) -> None:
        job = "    needs: [a, b-c]\n    permissions:\n      contents: read\n      actions: write\n    steps:\n      - run: true\n"
        self.assertEqual(needs_of(job), ["a", "b-c"])
        self.assertEqual(permissions_of(job), {"contents": "read", "actions": "write"})
        self.assertEqual(permissions_of("    permissions: {}\n    steps:\n      - run: true\n"), {})
        with self.assertRaises(WorkflowParseError):
            permissions_of("    permissions: write-all\n    steps:\n      - run: true\n")
        with self.assertRaises(WorkflowParseError):
            permissions_of("    steps:\n      - run: true\n")
        with self.assertRaises(WorkflowParseError):
            needs_of("    needs:\n      - a\n    steps:\n      - run: true\n")

    def test_the_keys_of_a_step_whichever_comes_first(self) -> None:
        first_env = "name: One\n        env:\n          A: ${{ x }}\n          B: 2\n        run: echo\n"
        first_uses = "uses: actions/checkout@v1\n        with:\n          ref: x\n"
        self.assertEqual(step_env(first_env), {"A": "${{ x }}", "B": "2"})
        self.assertEqual(step_name(first_env), "One")
        self.assertEqual(step_with(first_uses), {"ref": "x"})
        self.assertEqual(step_env(first_uses), {})


def needs_closure(jobs: dict[str, str], name: str) -> set[str]:
    """The jobs that job `name` needs, directly or through other jobs."""
    found: set[str] = set()
    todo = list(needs_of(jobs[name]))
    while todo:
        job = todo.pop()
        if job not in found:
            found.add(job)
            todo.extend(needs_of(jobs[job]))
    return found


class ReleaseWorkflow(unittest.TestCase):
    @classmethod
    def setUpClass(cls) -> None:
        cls.jobs = split_jobs(WORKFLOW)
        cls.text = without_comments(WORKFLOW)

    def test_the_jobs_are_the_expected_ones(self) -> None:
        self.assertEqual(list(self.jobs), JOBS)

    def test_the_triggers_are_a_tag_push_and_a_manual_run_without_inputs(self) -> None:
        found = re.search(r"^on:\n((?:  .*\n|\n)+)", self.text, flags=re.M)
        self.assertIsNotNone(found, "no `on:` block")
        lines = [line for line in found.group(1).splitlines() if line.strip()]
        self.assertEqual(lines, ["  push:", '    tags: ["v*"]', "  workflow_dispatch:"])
        self.assertNotIn("inputs", found.group(1))

    def test_the_concurrency_groups_are_the_three_and_nothing_is_cancelled(self) -> None:
        self.assertEqual(len(re.findall(r"^\s*concurrency:", self.text, flags=re.M)), 1, "one concurrency block, at the top level")
        found = re.search(r"^concurrency:\n  group: (.*)\n  cancel-in-progress: (.*)$", self.text, flags=re.M)
        self.assertIsNotNone(found, "the top-level concurrency block is not `group:` then `cancel-in-progress:`")
        group, cancel = found.groups()
        self.assertEqual(cancel, "false")
        self.assertEqual({name for name in re.findall(r"'([^']*)'", group) if name.startswith("release")}, CONCURRENCY_GROUPS)
        # The exact expression: a tag push is `release` (or `release-candidate` for -rc.), every other event `release-build-only`.
        self.assertEqual(
            group,
            "${{ github.event_name == 'push' && (contains(github.ref, '-rc.') && 'release-candidate' || 'release') || 'release-build-only' }}",
        )

    def test_the_tag_name_of_the_event_is_read_in_validate_only(self) -> None:
        self.assertEqual(len(re.findall(r"github\.ref_name", self.text)), 1)
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                runs = " ".join(step_run(step) for step in steps_of(job))
                self.assertNotRegex(runs, re.compile(r"github[._]ref", re.I), "the ref of the event read in a run: step")
                tags = [step_env(step).get("RELEASE_TAG") for step in steps_of(job)]
                for tag in tags:
                    if tag is not None:
                        self.assertEqual(tag, "${{ github.ref_name }}" if name == "validate" else "${{ needs.validate.outputs.tag }}")
        self.assertEqual(
            block(header_of(self.jobs["validate"]), "outputs", 4),
            {
                "version": "${{ steps.check.outputs.version || steps.current.outputs.version }}",
                "tag": "${{ steps.check.outputs.tag || steps.current.outputs.tag }}",
            },
        )
        for name in ("verify", "publish"):
            with self.subTest(reads_the_tag=name):
                tags = [step_env(step).get("RELEASE_TAG") for step in steps_of(self.jobs[name])]
                self.assertIn("${{ needs.validate.outputs.tag }}", tags)

    def test_validate_reads_the_tag_on_a_push_and_the_sources_on_a_manual_run(self) -> None:
        by_if = {step_if(step): step for step in steps_of(self.jobs["validate"]) if step_if(step)}
        self.assertEqual(set(by_if), {PUSH_ONLY, MANUAL_ONLY})
        self.assertEqual(step_env(by_if[PUSH_ONLY]), {"RELEASE_TAG": "${{ github.ref_name }}"})
        self.assertEqual(step_run(by_if[PUSH_ONLY]).strip(), "build/release/check-version.sh")
        self.assertEqual(step_env(by_if[MANUAL_ONLY]), {})
        self.assertEqual(step_run(by_if[MANUAL_ONLY]).strip(), "build/release/check-version.sh --current")

    def test_the_ci_wait_runs_on_a_push_only(self) -> None:
        waits = [step for step in steps_of(self.jobs["ci-gate"]) if "actions/workflows/ci.yml/runs" in step]
        self.assertEqual(len(waits), 1)
        self.assertEqual(step_if(waits[0]), PUSH_ONLY)

    def test_the_signing_job_is_skipped_on_a_manual_run_and_so_is_everything_that_needs_it(self) -> None:
        self.assertEqual(key_of(self.jobs[SIGN_JOB], "if"), PUSH_ONLY)
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                if name != SIGN_JOB:
                    self.assertIsNone(key_of(job, "if"), "a job-level `if:` that could undo the skip of the signing job")
                for step in steps_of(job):
                    condition = step_if(step) or ""
                    if name != SIGN_JOB or step_name(step) != "Remove the keyring and the work folder":
                        self.assertNotRegex(condition, r"always|failure|cancelled", "a step that runs when a job it needs was skipped")
        holders = {SIGN_JOB}
        for name, job in self.jobs.items():
            writes = "write" in permissions_of(job).values() or "id-token" in permissions_of(job)
            if writes or key_of(job, "environment") is not None or SECRETS.search(job):
                holders.add(name)
        self.assertLessEqual(holders, {SIGN_JOB, WRITE_JOB})
        for name in holders - {SIGN_JOB}:
            with self.subTest(holder=name):
                self.assertIn(SIGN_JOB, needs_closure(self.jobs, name), "a job with write access, an environment or a secret that a manual run can reach")

    def test_every_job_needs_jobs_that_exist(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertLessEqual(set(needs_of(job)), set(self.jobs) - {name})

    def test_nothing_is_granted_by_default(self) -> None:
        self.assertEqual(re.findall(r"^permissions:.*$", self.text, flags=re.M), ["permissions: {}"])

    def test_only_publish_writes(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                permissions = permissions_of(job)
                if name == WRITE_JOB:
                    self.assertEqual(permissions, {"contents": "write"})
                else:
                    self.assertNotIn("write", permissions.values())
                    self.assertEqual(permissions.get("contents"), "read")

    def test_only_the_signing_job_has_an_environment(self) -> None:
        self.assertEqual(re.findall(r"^ *environment:.*$", self.text, flags=re.M), ["    environment: release-signing"])
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertEqual(key_of(job, "environment"), "release-signing" if name == SIGN_JOB else None)

    def test_the_signing_secret_appears_only_in_the_sign_step(self) -> None:
        self.assertEqual(len(SECRETS.findall(self.text)), 1)
        self.assertEqual(self.text.count(SECRET), 2, "the name of the secret is the variable and the secret, nowhere else")
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                if name != SIGN_JOB:
                    self.assertNotIn(SECRET, job)
                    self.assertIsNone(SECRETS.search(job))
                    continue
                holders = [step for step in steps_of(job) if SECRETS.search(step)]
                self.assertEqual([step_name(step) for step in holders], [SIGN_STEP])
                self.assertEqual(step_env(holders[0]), {SECRET: "${{ secrets.%s }}" % SECRET})
                self.assertIn("build/release/sign-flatpak-repo.sh --sign ", step_run(holders[0]))
                self.assertNotIn("--unpack", holders[0])
                self.assertNotIn(SECRET, header_of(job))

    def test_the_token_goes_only_where_it_is_needed(self) -> None:
        before_jobs = without_comments(WORKFLOW.split("\njobs:\n", 1)[0])
        self.assertIsNone(TOKENS.search(before_jobs))
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                if name not in GH_TOKEN_JOBS:
                    self.assertIsNone(TOKENS.search(job))
                    continue
                # only as `GH_TOKEN: ${{ github.token }}` in the env of a step, never for the whole job or as an input
                holders = sum(step_env(step).get("GH_TOKEN") == "${{ github.token }}" for step in steps_of(job))
                self.assertGreater(holders, 0)
                self.assertEqual(job.count("github.token"), holders)
                self.assertIsNone(re.search(r"\bGITHUB_TOKEN\b|\bgithub\[", job))
                self.assertNotIn("GH_TOKEN", block(header_of(job), "env", 4))

    def test_every_pin_comes_from_the_job_that_made_it(self) -> None:
        used: set[str] = set()
        for name, job in self.jobs.items():
            consumer_pins = {var: value for step in steps_of(job) for var, value in step_env(step).items() if "EXPECT_" in var}
            with self.subTest(job=name):
                self.assertEqual(job.count("EXPECT_"), len(consumer_pins), "an EXPECT_ name that is not the variable of a step's env")
                for var, value in consumer_pins.items():
                    self.assertIn(var, EXPECT_SOURCES)
                    self.assertEqual(value, "${{ %s }}" % EXPECT_SOURCES[var], var)
                    _, producer, _, output = EXPECT_SOURCES[var].split(".")
                    self.assertIn(producer, needs_of(job), f"{var} is read from {producer}, which this job does not need")
                    self.assertIn(output, outputs_of(self.jobs[producer]), f"{producer} has no output {output}")
                    used.add(var)
        self.assertEqual(used, set(EXPECT_SOURCES), "a pin in the table that no job reads")

    def test_every_checkout_is_pinned_and_keeps_no_credentials(self) -> None:
        checkouts = 0
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                steps = [step for step in steps_of(job) if CHECKOUT.search(step)]
                self.assertEqual(len(CHECKOUT.findall(job)), len(steps), "actions/checkout named outside a `uses:` of its own")
                for step in steps:
                    self.assertRegex(normalised(step), PINNED_CHECKOUT, "not a `uses: actions/checkout@<40 hex digits>` line")
                    self.assertEqual(step_with(step).get("persist-credentials"), "false")
                checkouts += len(steps)
        self.assertGreater(checkouts, 0)

    def test_every_job_has_a_timeout(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertRegex(key_of(job, "timeout-minutes") or "", r"^[1-9][0-9]*$")

    def test_no_failure_is_ignored(self) -> None:
        self.assertNotIn("continue-on-error", self.text)

    def test_ci_and_release_pin_the_same_rustup(self) -> None:
        ci = without_comments((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        for key in ("RUSTUP_VERSION", "RUSTUP_SHA256"):
            with self.subTest(key=key):
                pattern = re.compile(r"^  %s: \"?([0-9a-f.]+)\"?$" % key, re.M)
                pins = pattern.findall(ci) + pattern.findall(self.text)
                self.assertEqual(len(pins), 2, f"{key}: one workflow-level pin in each workflow")
                self.assertEqual(pins[0], pins[1], f"{key} differs between ci.yml and release.yml")
        for name, text in (("ci.yml", ci), ("release.yml", self.text)):
            with self.subTest(workflow=name):
                self.assertNotIn("sh.rustup.rs", text, "rustup must come from the pinned rustup-init")
                downloads = re.findall(r"rustup/archive/(\S+?)/x86_64-unknown-linux-gnu/rustup-init", text)
                self.assertTrue(downloads, "no rustup-init download")
                self.assertEqual(set(downloads), {"${RUSTUP_VERSION}"}, "a rustup-init download not from RUSTUP_VERSION")
                self.assertEqual(text.count('echo "$RUSTUP_SHA256  $dir/rustup-init" | sha256sum -c -'), len(downloads), "a rustup-init download without its hash check")


if __name__ == "__main__":
    unittest.main()
