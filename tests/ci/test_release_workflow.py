"""Who holds which secret, token and permission in release.yml, and where its pins come from.

No YAML parser: the workflow keeps a fixed layout (jobs at 2 spaces, their keys at 4, steps at 6, step keys at 8) and the
parser below refuses anything else, so a change of layout fails here instead of passing unseen.
"""

import re
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = (ROOT / ".github/workflows/release.yml").read_text(encoding="utf-8")
FLATPAK_LIB = (ROOT / "build/release/flatpak-lib.sh").read_text(encoding="utf-8")
BUILD_FLATPAK = (ROOT / "build/flatpak/build-flatpak.sh").read_text(encoding="utf-8")

JOBS = [
    "validate", "ci-gate", "build-appimage", "build-tarball", "build-flatpak", "prepare-flatpak", "check-flatpak",
    "sign-flatpak", "finish-flatpak", "check-bundle", "verify", "attest", "publish", "post-publish",
]
SIGN_JOB = "sign-flatpak"
SIGN_STEP = "Sign the Flatpak repository"
SECRET = "FLATPAK_GPG_PRIVATE_KEY"
GH_TOKEN_JOBS = ("validate", "ci-gate", "prepare-flatpak", "sign-flatpak", "publish", "post-publish")
WRITE_JOB = "publish"
ATTEST_JOB = "attest"
BUNDLE_JOB = "check-bundle"
POST_JOB = "post-publish"
# The Flatpak jobs that run once per release arch (a matrix), and the ones that run once for all of them.
MATRIX_JOBS = ("build-flatpak", "check-bundle", "post-publish")
SINGLE_FLATPAK_JOBS = ("prepare-flatpak", "check-flatpak", "sign-flatpak", "finish-flatpak")
RUNNERS = {"x86_64": "ubuntu-24.04", "aarch64": "ubuntu-24.04-arm"}
# The one place besides the sign step that names the secret: ci-gate asks whether a secret of that name exists outside the
# environment (a boolean, never the value) and fails if it does.
KEY_CHECK_STEP = "Refuse a signing key outside the environment"
KEY_CHECK_ENV = {"KEY_OUTSIDE_ENVIRONMENT": "${{ secrets.FLATPAK_GPG_PRIVATE_KEY != '' }}"}
ENV_CHECK_STEP = "Check the protection of release-signing"
ENV_CHECK_RUN = "python3 -I build/release/check_signing_env.py"

# The graph: the jobs each job needs directly. The approval of release-signing comes when the jobs that can fail for an ordinary
# reason are green (the sign job needs all of them); what runs after it fails only on tampering or a bug.
NEEDS = {
    "validate": set(),
    "ci-gate": {"validate"},
    "build-appimage": {"validate"},
    "build-tarball": {"validate"},
    "build-flatpak": {"validate"},
    "prepare-flatpak": {"validate", "build-flatpak"},
    "check-flatpak": {"validate", "build-flatpak", "prepare-flatpak"},
    "sign-flatpak": {"validate", "ci-gate", "build-appimage", "build-tarball", "build-flatpak", "prepare-flatpak", "check-flatpak"},
    "finish-flatpak": {"validate", "build-flatpak", "prepare-flatpak", "sign-flatpak"},
    "check-bundle": {"validate", "build-flatpak", "finish-flatpak"},
    "verify": {"validate", "build-appimage", "build-tarball", "finish-flatpak", "check-bundle"},
    "attest": {"validate", "verify"},
    "publish": {"validate", "ci-gate", "verify", "attest", "finish-flatpak"},
    "post-publish": {"validate", "publish"},
}

# The permissions of every job. Only publish writes to the repository, only attest has an OIDC token and writes attestations, and
# only publish and post-publish read them.
PERMISSIONS = {
    "validate": {"contents": "read"},
    "ci-gate": {"contents": "read", "actions": "read"},
    "build-appimage": {"contents": "read"},
    "build-tarball": {"contents": "read"},
    "build-flatpak": {"contents": "read"},
    "prepare-flatpak": {"contents": "read"},
    "check-flatpak": {"contents": "read"},
    "sign-flatpak": {"contents": "read", "actions": "read"},
    "finish-flatpak": {"contents": "read"},
    "check-bundle": {"contents": "read"},
    "verify": {"contents": "read"},
    "attest": {"contents": "read", "id-token": "write", "attestations": "write", "artifact-metadata": "write"},
    "publish": {"contents": "write", "attestations": "read"},
    "post-publish": {"contents": "read", "attestations": "read"},
}
PUSH_ONLY = "github.event_name == 'push'"
MANUAL_ONLY = "github.event_name == 'workflow_dispatch'"
CONCURRENCY_GROUPS = {"release", "release-candidate", "release-build-only"}

# The variable each job reads a pin from and the output it comes from: a pin read from the wrong job pins nothing.
EXPECT_SOURCES = {
    "KUICKSHARE_EXPECT_VERSION": "needs.validate.outputs.version",
    "EXPECT_SHA256_APPIMAGE": "needs.build-appimage.outputs.appimage_sha256",
    "EXPECT_SHA256_ZSYNC": "needs.build-appimage.outputs.zsync_sha256",
    "EXPECT_SHA256_TARBALL": "needs.build-tarball.outputs.tarball_sha256",
    "EXPECT_SHA256_FLATPAK_X86_64": "needs.finish-flatpak.outputs.flatpak_sha256_x86_64",
    "EXPECT_COMMITS_SHA256_X86_64": "needs.build-flatpak.outputs.commits_sha256_x86_64",
    "EXPECT_REFS_SHA256_X86_64": "needs.build-flatpak.outputs.refs_sha256_x86_64",
    "EXPECT_SHA256_FLATPAK_AARCH64": "needs.finish-flatpak.outputs.flatpak_sha256_aarch64",
    "EXPECT_COMMITS_SHA256_AARCH64": "needs.build-flatpak.outputs.commits_sha256_aarch64",
    "EXPECT_REFS_SHA256_AARCH64": "needs.build-flatpak.outputs.refs_sha256_aarch64",
    # a matrix job reads the output of its own arch by name
    "EXPECT_SHA256_FLATPAK": "needs.finish-flatpak.outputs[format('flatpak_sha256_{0}', matrix.arch)]",
    "EXPECT_REFS_SHA256": "needs.build-flatpak.outputs[format('refs_sha256_{0}', matrix.arch)]",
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


def release_arches() -> list[str]:
    found = re.search(r'^release_arches="([a-z0-9_ ]+)"$', FLATPAK_LIB, flags=re.M)
    if found is None:
        raise WorkflowParseError("no release_arches=\"...\" line in build/release/flatpak-lib.sh")
    return found.group(1).split()


def build_flatpak_arms() -> set[str]:
    """The arches the case of build-flatpak.sh knows (the arms before its `*)` fallback)."""
    body = re.search(r"^case \$arch in\n(.*?)^esac$", BUILD_FLATPAK, flags=re.M | re.S)
    if body is None:
        raise WorkflowParseError("no `case $arch in` in build/flatpak/build-flatpak.sh")
    return set(re.findall(r"^([a-z0-9_]+)\)$", body.group(1), flags=re.M))


def matrix_of(job: str) -> list[tuple[str, str]]:
    """The (arch, runner) pairs of the `include:` list of the matrix of a job."""
    strategy = re.search(r"^    strategy:\n((?:      .*\n|\n)+)", header_of(job), flags=re.M)
    if strategy is None:
        raise WorkflowParseError("a matrix job without `strategy:`")
    text = strategy.group(1)
    if "fail-fast: false" not in text:
        raise WorkflowParseError("a matrix without fail-fast: false")
    return re.findall(r"^          - arch: (\S+)\n            runner: (\S+)$", text, flags=re.M)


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


def without_key_check(job: str) -> str:
    """The job without the step of ci-gate that asks whether the signing key exists outside the environment."""
    return header_of(job) + "".join(step for step in steps_of(job) if step_name(step) != KEY_CHECK_STEP)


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
                "branch": "${{ steps.check.outputs.branch || steps.current.outputs.branch }}",
            },
        )
        for name in ("verify", "publish", POST_JOB):
            with self.subTest(reads_the_tag=name):
                tags = [step_env(step).get("RELEASE_TAG") for step in steps_of(self.jobs[name])]
                self.assertIn("${{ needs.validate.outputs.tag }}", tags)

    def test_validate_reads_the_tag_on_a_push_and_the_sources_on_a_manual_run(self) -> None:
        by_if = {step_if(step): step for step in steps_of(self.jobs["validate"]) if step_if(step)}
        self.assertEqual(set(by_if), {PUSH_ONLY, MANUAL_ONLY})
        self.assertEqual(step_env(by_if[PUSH_ONLY]), {"RELEASE_TAG": "${{ github.ref_name }}", "GH_TOKEN": "${{ github.token }}"})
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
            if writes or key_of(job, "environment") is not None or SECRETS.search(without_key_check(job)):
                holders.add(name)
        self.assertEqual(holders, {SIGN_JOB, ATTEST_JOB, WRITE_JOB})
        for name in holders - {SIGN_JOB}:
            with self.subTest(holder=name):
                self.assertIn(SIGN_JOB, needs_closure(self.jobs, name), "a job with write access, an environment or a secret that a manual run can reach")

    def test_every_job_needs_jobs_that_exist(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertLessEqual(set(needs_of(job)), set(self.jobs) - {name})

    def test_nothing_is_granted_by_default(self) -> None:
        self.assertEqual(re.findall(r"^permissions:.*$", self.text, flags=re.M), ["permissions: {}"])

    def test_the_graph_is_the_one_of_the_release(self) -> None:
        self.assertEqual({name: set(needs_of(job)) for name, job in self.jobs.items()}, NEEDS)

    def test_every_job_has_the_permissions_of_the_table(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertEqual(permissions_of(job), PERMISSIONS[name])

    def test_only_publish_writes_the_repository_and_only_attest_attests(self) -> None:
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                permissions = permissions_of(job)
                self.assertEqual(permissions.get("contents") == "write", name == WRITE_JOB)
                self.assertEqual(permissions.get("id-token") == "write", name == ATTEST_JOB)
                self.assertEqual(permissions.get("attestations") == "write", name == ATTEST_JOB)
                self.assertEqual(permissions.get("artifact-metadata") == "write", name == ATTEST_JOB)
                self.assertEqual(permissions.get("attestations") == "read", name in (WRITE_JOB, POST_JOB))
                self.assertLessEqual(set(permissions.values()), {"read", "write"})

    def test_attest_has_no_checkout_and_attests_the_six_files_with_a_pinned_action(self) -> None:
        job = self.jobs[ATTEST_JOB]
        self.assertNotIn("actions/checkout", job)
        self.assertEqual(job.count("actions/attest@"), 1)
        self.assertRegex(job, r"uses: actions/attest@[0-9a-f]{40} # v\d+\.\d+\.\d+\n")
        subjects = block(normalised([step for step in steps_of(job) if "actions/attest@" in step][0]), "with", 8)
        self.assertEqual(subjects, {"subject-path": "|"})
        names = ("KuickShare-x86_64.AppImage", "KuickShare-x86_64.AppImage.zsync", "KuickShare-aarch64.flatpak", "KuickShare-x86_64.flatpak",
                 "KuickShare-x86_64.tar.gz", "SHA256SUMS")
        for name in names:
            self.assertIn(f"release-assets/{name}\n", job)
        self.assertEqual(len(re.findall(r"^\s+release-assets/\S+$", job, flags=re.M)), len(names), "the subjects of the attestation")
        self.assertIn(f'-eq {len(names)}', job, "the file count check of attest")

    def test_check_bundle_installs_the_bundle_and_hands_nothing_on(self) -> None:
        job = self.jobs[BUNDLE_JOB]
        self.assertEqual(outputs_of(job), set())
        self.assertNotIn("upload-artifact", job)
        self.assertIsNone(TOKENS.search(job))
        self.assertIsNone(SECRETS.search(job))
        self.assertNotIn("GITHUB_OUTPUT", job)
        self.assertIsNone(key_of(job, "environment"))
        self.assertIsNone(re.search(r"^    env:", header_of(job), flags=re.M))
        runs = [step_run(step).strip() for step in steps_of(job) if "check-flatpak-bundle.sh" in step_run(step)]
        self.assertEqual(
            runs,
            ['build/release/check-flatpak-bundle.sh "asset-flatpak/$KUICKSHARE_FLATPAK_ARCH/KuickShare-$KUICKSHARE_FLATPAK_ARCH.flatpak" '
             '"flatpak-refs/$KUICKSHARE_FLATPAK_ARCH/refs.txt"'],
        )
        steps = [step for step in steps_of(job) if "check-flatpak-bundle.sh" in step_run(step)]
        self.assertEqual(step_env(steps[0]).get("KUICKSHARE_FLATPAK_ARCH"), "${{ matrix.arch }}")

    def test_the_release_bundle_is_made_by_finish_flatpak_from_the_signed_repository(self) -> None:
        uploads = {step_with(step).get("name"): step_with(step).get("path") for name, job in self.jobs.items()
                   for step in steps_of(job) if "upload-artifact" in step}
        arches = release_arches()
        for arch in arches:
            self.assertEqual(uploads[f"asset-flatpak-{arch}"], f"flatpak-site/KuickShare-{arch}.flatpak")
        self.assertEqual(sum("name: asset-flatpak-" in step for step in steps_of(self.jobs["finish-flatpak"]) if "upload-artifact" in step), len(arches))
        self.assertFalse(any(name.startswith("flatpak_sha256") for name in outputs_of(self.jobs["build-flatpak"])))
        self.assertEqual(
            outputs_of(self.jobs["finish-flatpak"]),
            {"site_sha256", "base_sha"} | {f"flatpak_sha256_{arch}" for arch in arches},
        )

    def test_the_protection_of_the_signing_environment_is_checked_before_the_ci_wait_and_before_the_key(self) -> None:
        for name, only_push_after in (("ci-gate", True), (SIGN_JOB, False)):
            with self.subTest(job=name):
                steps = steps_of(self.jobs[name])
                checks = [step for step in steps if step_name(step) == ENV_CHECK_STEP]
                self.assertEqual(len(checks), 1)
                self.assertIsNone(step_if(checks[0]), "the check runs on a push and on a manual run")
                self.assertEqual(step_run(checks[0]).strip(), ENV_CHECK_RUN)
                self.assertEqual(step_env(checks[0]), {"GH_TOKEN": "${{ github.token }}"})
                index = steps.index(checks[0])
                self.assertTrue(CHECKOUT.search(steps[index - 1]), "the script comes from the checkout of the commit of the run")
                if name == SIGN_JOB:
                    self.assertEqual(index, 1, "the first step after the checkout, before anything is installed or downloaded")
                    secret_step = next(i for i, step in enumerate(steps) if SECRETS.search(step))
                    self.assertLess(index, secret_step)
                    self.assertNotIn("GH_TOKEN", step_env(steps[secret_step]))
                else:
                    wait = next(i for i, step in enumerate(steps) if "actions/workflows/ci.yml/runs" in step)
                    self.assertLess(index, wait)

    def test_a_candidate_has_no_site_and_every_flatpak_job_gets_the_branch(self) -> None:
        branch = "${{ needs.validate.outputs.branch }}"
        for name in ("build-flatpak", "prepare-flatpak", "check-flatpak", SIGN_JOB, "finish-flatpak", POST_JOB):
            self.assertEqual(block(header_of(self.jobs[name]), "env", 4).get("KUICKSHARE_FLATPAK_BRANCH"), branch, name)
        # check-bundle has no job-level env (it hands nothing on and keeps to its step), so the branch is on its step
        self.assertIn(branch, [step_env(step).get("KUICKSHARE_FLATPAK_BRANCH") for step in steps_of(self.jobs[BUNDLE_JOB])])
        not_candidate = "needs.validate.outputs.branch != 'beta'"
        candidate = "needs.validate.outputs.branch == 'beta'"
        for name in ("finish-flatpak", "publish"):
            site_steps = [step for step in steps_of(self.jobs[name]) if re.search(r"^\s+name: flatpak-site$", step, flags=re.M)]
            self.assertEqual(len(site_steps), 1, name)
            self.assertEqual(step_if(site_steps[0]), not_candidate, f"the site artifact of {name} is for a release only")
        publishes = [step for step in steps_of(self.jobs["publish"]) if "build/release/publish.sh" in step_run(step)]
        self.assertEqual(sorted(step_if(step) for step in publishes), sorted([candidate, not_candidate]))
        for step in publishes:
            has_site = any(var.startswith("SITE_") or var == "EXPECT_SITE_SHA256" for var in step_env(step))
            self.assertEqual(has_site, step_if(step) == not_candidate, "site inputs for a release only")

    def test_a_candidate_appimage_follows_its_own_tag_for_updates(self) -> None:
        builds = [step for step in steps_of(self.jobs["build-appimage"]) if "build/build-appimage.sh" in step_run(step)]
        self.assertEqual(len(builds), 1)
        self.assertEqual(
            step_env(builds[0]),
            {"KUICKSHARE_UPDATE_CHANNEL": "${{ needs.validate.outputs.branch == 'beta' && needs.validate.outputs.tag || 'latest' }}"},
        )

    def test_post_publish_writes_nothing_and_reads_its_download_url_from_one_variable(self) -> None:
        job = self.jobs[POST_JOB]
        self.assertEqual(needs_closure(self.jobs, POST_JOB) >= {"publish", SIGN_JOB}, True)
        runs = [step for step in steps_of(job) if "post-publish.sh" in step_run(step)]
        self.assertEqual(len(runs), 1)
        env = step_env(runs[0])
        # A release downloads from releases/latest/download (the README link); a candidate is never the latest release, so it
        # downloads from the URL of its own tag.
        self.assertEqual(
            env["DOWNLOAD_BASE_URL"],
            "https://github.com/${{ github.repository }}/releases/${{ needs.validate.outputs.branch == 'beta' && "
            "format('download/{0}', needs.validate.outputs.tag) || 'latest/download' }}",
        )
        self.assertEqual(block(header_of(job), "env", 4).get("KUICKSHARE_FLATPAK_BRANCH"), "${{ needs.validate.outputs.branch }}")
        self.assertEqual(env["GH_TOKEN"], "${{ github.token }}")
        self.assertEqual(len(re.findall(r"DOWNLOAD_BASE_URL:", job)), 1, "the download base URL is written once")
        self.assertNotIn("upload-artifact", job)
        self.assertNotIn("GITHUB_OUTPUT", job)
        self.assertNotIn("outputs:", header_of(job))

    def test_only_the_signing_job_has_an_environment(self) -> None:
        self.assertEqual(re.findall(r"^ *environment:.*$", self.text, flags=re.M), ["    environment: release-signing"])
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                self.assertEqual(key_of(job, "environment"), "release-signing" if name == SIGN_JOB else None)

    def test_the_signing_secret_appears_only_in_the_sign_step_and_as_a_boolean_in_ci_gate(self) -> None:
        self.assertEqual(len(SECRETS.findall(self.text)), 2)
        for name, job in self.jobs.items():
            with self.subTest(job=name):
                if name == "ci-gate":
                    holders = [step for step in steps_of(job) if SECRETS.search(step) or SECRET in step]
                    self.assertEqual([step_name(step) for step in holders], [KEY_CHECK_STEP])
                    self.assertEqual(step_env(holders[0]), KEY_CHECK_ENV)
                    self.assertEqual(len(SECRETS.findall(job)), 1)
                    self.assertNotIn("secrets.", step_run(holders[0]))
                    self.assertNotIn(SECRET, header_of(job))
                    self.assertIn("exit 1", step_run(holders[0]))
                elif name != SIGN_JOB:
                    self.assertNotIn(SECRET, job)
                    self.assertIsNone(SECRETS.search(job))
                else:
                    holders = [step for step in steps_of(job) if SECRETS.search(step)]
                    self.assertEqual([step_name(step) for step in holders], [SIGN_STEP])
                    self.assertEqual(step_env(holders[0]), {SECRET: "${{ secrets.%s }}" % SECRET})
                    self.assertIn("build/release/sign-flatpak-repo.sh --sign ", step_run(holders[0]))
                    self.assertNotIn("--unpack", holders[0])
                    self.assertNotIn(SECRET, header_of(job))
                    self.assertEqual(self.text.count(SECRET), job.count(SECRET) + self.jobs["ci-gate"].count(SECRET))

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
            pin_list = [(var, value) for step in steps_of(job) for var, value in step_env(step).items() if "EXPECT_" in var]
            consumer_pins = dict(pin_list)
            with self.subTest(job=name):
                declared = re.findall(r"(?<!\$)(?<!\$\{)EXPECT_\w+", job)
                self.assertEqual(len(declared), len(pin_list), "an EXPECT_ name that is not the variable of a step's env")
                for used_var in re.findall(r"\$\{?(EXPECT_\w+)", job):
                    self.assertIn(used_var, consumer_pins, "a run script reads an EXPECT_ variable its step does not set")
                for var, value in consumer_pins.items():
                    self.assertIn(var, EXPECT_SOURCES)
                    self.assertEqual(value, "${{ %s }}" % EXPECT_SOURCES[var], var)
                    source = re.fullmatch(r"needs\.([a-z-]+)\.outputs(?:\.(\w+)|\[format\('(\w+)_\{0\}', matrix\.arch\)\])", EXPECT_SOURCES[var])
                    self.assertIsNotNone(source, EXPECT_SOURCES[var])
                    producer = source.group(1)
                    # a matrix job reads the output of its own arch: every arch of its matrix must have one
                    outputs = [source.group(2)] if source.group(2) else [f"{source.group(3)}_{arch}" for arch, _ in matrix_of(job)]
                    self.assertIn(producer, needs_of(job), f"{var} is read from {producer}, which this job does not need")
                    for output in outputs:
                        self.assertIn(output, outputs_of(self.jobs[producer]), f"{producer} has no output {output}")
                    used.add(var)
        self.assertEqual(used, set(EXPECT_SOURCES), "a pin in the table that no job reads")

    def test_the_release_arches_agree(self) -> None:
        arches = release_arches()
        self.assertTrue(arches)
        self.assertLessEqual(set(arches), build_flatpak_arms(), "an arch is released that build-flatpak.sh cannot build")
        ci = without_comments((ROOT / ".github/workflows/ci.yml").read_text(encoding="utf-8"))
        ci_matrix = re.findall(r"^          - arch: (\S+)\n            runner: (\S+)$", ci, flags=re.M)
        for arch, runner in ci_matrix:
            self.assertIn(arch, RUNNERS, f"CI builds {arch}, which has no runner in RUNNERS")
            self.assertEqual(runner, RUNNERS[arch], f"CI runs {arch} on {runner}")
        self.assertEqual(sorted(arches), sorted(arch for arch, _ in ci_matrix), "the arches of the release and of CI's Flatpak matrix differ")
        for name in MATRIX_JOBS:
            with self.subTest(job=name):
                self.assertEqual(matrix_of(self.jobs[name]), [(arch, RUNNERS[arch]) for arch in arches])
                self.assertEqual(key_of(self.jobs[name], "runs-on"), "${{ matrix.runner }}")
        for name in SINGLE_FLATPAK_JOBS:
            with self.subTest(job=name):
                self.assertEqual(key_of(self.jobs[name], "runs-on"), "ubuntu-24.04")
                self.assertNotIn("strategy:", header_of(self.jobs[name]))
        # every arch has its own artifacts and pins in the jobs that run once
        for arch in arches:
            for name, artifact in (("prepare-flatpak", "flatpak-commits"), ("check-flatpak", "flatpak-refs"), (SIGN_JOB, "flatpak-refs"),
                                   ("finish-flatpak", "flatpak-refs")):
                downloads = [step_with(step) for step in steps_of(self.jobs[name]) if "download-artifact" in step]
                self.assertIn({"name": f"{artifact}-{arch}", "path": f"{artifact}/{arch}"}, downloads, f"{name}: {artifact}-{arch}")
        # each output named by arch takes its value from the leg of that arch, and every arch has both outputs
        build_outputs = block(header_of(self.jobs["build-flatpak"]), "outputs", 4)
        self.assertEqual(set(build_outputs), {f"{kind}_sha256_{arch}" for kind in ("commits", "refs") for arch in arches})
        for name, value in build_outputs.items():
            arch = name.rsplit("_sha256_", 1)[1]
            kind = name.split("_sha256_", 1)[0]
            self.assertEqual(value, "${{ matrix.arch == '%s' && steps.hash.outputs.%s || '' }}" % (arch, kind), name)
        # no download of the Flatpak files of the arches by a pattern or an id the build did not name
        for name, job in self.jobs.items():
            for step in steps_of(job):
                if "download-artifact" in step and name != "verify":
                    self.assertNotIn("pattern:", step, f"{name} downloads by a pattern")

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
