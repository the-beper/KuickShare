"""build/ci/changes.sh decides which CI jobs a pull request needs: it is run here in temporary git repositories."""

import os
import subprocess
import tempfile
import unittest
from pathlib import Path

SCRIPT = Path(__file__).resolve().parents[2] / "build/ci/changes.sh"

# Not code: nothing runs for these (README.md covers any Markdown file, also under build/ and third_party/).
DOCS = [
    "README.md",
    "THIRD_PARTY.md",
    "docs/usage.md",
    "docs/diagram.svg",
    "LICENSE",
    ".gitignore",
    ".editorconfig",
    ".github/CODEOWNERS",
    ".github/pull_request_template.md",
    ".github/ISSUE_TEMPLATE/bug_report.yml",
    "build/release/README.md",
    "third_party/rqs_lib/README.md",
]
# Code only: the Rust and C++ sources, the scripts, the tests and the files that are neither docs nor packaging inputs.
CODE = [
    "src/core/app.rs",
    "src/core/io.github.the_beper.KuickShare1.xml",
    "src/core/dbus-payloads.txt",
    "src/shell/corebridge.cpp",
    "src/shell/corebridge.h",
    "tests/core/dbus_api.rs",
    "tests/shell/devicemodel_test.cpp",
    "tests/ci/test_changes.py",
    "scripts/po.py",
    "scripts/testing/run.sh",
    "build/screenshots.sh",
    "build/screenshots/shoot.sh",
    "third_party/rqs_lib/src/lib.rs",
    "deny.toml",
    ".gitattributes",
]
# Code and packaging: what the AppImage, the tarball and the Flatpak are built from, or how they are built.
PACKAGING = [
    "build/check.sh",
    "build/Containerfile",
    "build/flatpak/build-flatpak.sh",
    "build/release/publish.sh",
    ".github/workflows/ci.yml",
    ".github/dependabot.yml",
    "Cargo.toml",
    "Cargo.lock",
    "third_party/rqs_lib/Cargo.toml",
    "third_party/rqs_lib/Cargo.lock",
    "rust-toolchain.toml",
    "src/shell/CMakeLists.txt",
    "src/shell/qml/Main.qml",
    "src/shell/qml/pages/SettingsPage.qml",
    "data/io.github.the_beper.KuickShare.desktop",
    "po/it.po",
    "po/kuickshare.pot",
]


class Result:
    def __init__(self, process: subprocess.CompletedProcess[str], output_file: Path | None) -> None:
        self.stdout = process.stdout
        self.stderr = process.stderr
        self.outputs = output_file.read_text(encoding="utf-8").splitlines() if output_file else []

    @property
    def selection(self) -> tuple[str, str]:
        """The `code` and `packaging` values of the GITHUB_OUTPUT file."""
        values = dict(line.split("=", 1) for line in self.outputs)
        return values["code"], values["packaging"]


class ChangeSelection(unittest.TestCase):
    def setUp(self) -> None:
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.repo = Path(self.dir.name) / "repo"
        self.repo.mkdir()
        self.output = Path(self.dir.name) / "github-output"
        self.git("init", "-q", "-b", "main")
        self.git("config", "user.name", "CI Test")
        self.git("config", "user.email", "ci@example.invalid")
        self.write("README.md", "readme\n")
        self.write("docs/usage.md", "usage\n")
        self.write("src/core/app.rs", "// baseline\n")
        self.write("src/shell/qml/Main.qml", "// baseline\n")
        self.git("add", ".")
        self.git("commit", "-qm", "baseline")
        self.base = self.git("rev-parse", "HEAD").stdout.strip()

    def environment(self) -> dict[str, str]:
        """A copy of the environment without the variables the script reads and without git's own (a hook that runs the tests sets GIT_DIR and GIT_INDEX_FILE), with no user or system configuration."""
        env = {name: value for name, value in os.environ.items() if name not in ("EVENT_NAME", "BASE_SHA", "GITHUB_OUTPUT") and not name.startswith("GIT_")}
        env.update(GIT_CONFIG_GLOBAL=os.devnull, GIT_CONFIG_NOSYSTEM="1")
        return env

    def git(self, *args: str) -> subprocess.CompletedProcess[str]:
        return subprocess.run(
            ["git", *args], cwd=self.repo, env=self.environment(), text=True, encoding="utf-8",
            capture_output=True, check=True, timeout=15,
        )

    def write(self, path: str, value: str = "changed\n") -> None:
        file = self.repo / path
        file.parent.mkdir(parents=True, exist_ok=True)
        file.write_text(value, encoding="utf-8")

    def commit(self, message: str = "change") -> None:
        self.git("add", "--all")
        self.git("commit", "-qm", message)

    def commit_files(self, *paths: str) -> None:
        for path in paths:
            self.write(path)
        self.commit(", ".join(paths))

    def reset(self) -> None:
        self.git("reset", "-q", "--hard", self.base)

    def run_script(self, event: str | None = "pull_request", base: str | None = "base", *, to_file: bool = True) -> Result:
        """Runs the script. `base` "base" is the baseline commit; None leaves BASE_SHA unset; `event` None leaves EVENT_NAME unset."""
        env = self.environment()
        if event is not None:
            env["EVENT_NAME"] = event
        if base is not None:
            env["BASE_SHA"] = self.base if base == "base" else base
        if to_file:
            env["GITHUB_OUTPUT"] = str(self.output)
        process = subprocess.run(
            ["sh", str(SCRIPT)], cwd=self.repo, env=env, text=True, encoding="utf-8",
            capture_output=True, check=True, timeout=15,
        )
        return Result(process, self.output if to_file else None)

    def selection(self, **kwargs) -> tuple[str, str]:
        return self.run_script(**kwargs).selection

    def check_each(self, paths: list[str], expected: tuple[str, str]) -> None:
        """Every path alone, as the only change of a pull request."""
        for path in paths:
            with self.subTest(path=path):
                self.reset()
                self.commit_files(path)
                self.assertEqual(self.selection(), expected)

    def test_documentation_and_repository_chrome_run_nothing(self) -> None:
        self.check_each(DOCS, ("false", "false"))

    def test_all_the_documentation_together_runs_nothing(self) -> None:
        self.commit_files(*DOCS)
        self.assertEqual(self.selection(), ("false", "false"))

    def test_sources_scripts_and_tests_run_the_code_jobs_only(self) -> None:
        self.check_each(CODE, ("true", "false"))

    def test_a_change_under_tests_ci_runs_code_and_not_packaging(self) -> None:
        self.check_each(["tests/ci/test_doc_links.py", "tests/ci/test_release_workflow.py"], ("true", "false"))

    def test_the_packaging_inputs_run_code_and_packaging(self) -> None:
        self.check_each(PACKAGING, ("true", "true"))

    def test_an_existing_file_is_modified_not_only_added(self) -> None:
        for path, expected in (("README.md", ("false", "false")), ("src/core/app.rs", ("true", "false")), ("src/shell/qml/Main.qml", ("true", "true"))):
            with self.subTest(path=path):
                self.reset()
                self.commit_files(path)
                self.assertEqual(self.selection(), expected)

    def test_a_deleted_file_counts_as_a_change(self) -> None:
        for path, expected in (("docs/usage.md", ("false", "false")), ("src/core/app.rs", ("true", "false")), ("src/shell/qml/Main.qml", ("true", "true"))):
            with self.subTest(path=path):
                self.reset()
                (self.repo / path).unlink()
                self.commit("delete")
                self.assertEqual(self.selection(), expected)

    def test_a_file_moved_into_docs_counts_by_its_old_path(self) -> None:
        for path, expected in (("src/core/app.rs", ("true", "false")), ("src/shell/qml/Main.qml", ("true", "true"))):
            with self.subTest(path=path):
                self.reset()
                self.git("mv", path, "docs/" + path.rsplit("/", 1)[1])
                self.commit("move")
                self.assertEqual(self.selection(), expected)

    def test_a_pull_request_that_changes_nothing_runs_nothing(self) -> None:
        self.assertEqual(self.selection(), ("false", "false"))

    def test_a_change_reverted_in_a_later_commit_runs_nothing(self) -> None:
        self.commit_files("src/shell/qml/Main.qml")
        self.git("revert", "--no-edit", "HEAD")
        self.assertEqual(self.selection(), ("false", "false"))

    def test_the_most_demanding_file_of_several_commits_decides(self) -> None:
        self.commit_files("README.md")
        self.assertEqual(self.selection(), ("false", "false"))
        self.commit_files("src/core/app.rs")
        self.assertEqual(self.selection(), ("true", "false"))
        self.commit_files("po/it.po")
        self.assertEqual(self.selection(), ("true", "true"))
        self.commit_files("docs/usage.md")
        self.assertEqual(self.selection(), ("true", "true"))

    def test_a_pull_request_is_diffed_against_its_base_not_against_the_previous_commit(self) -> None:
        self.commit_files("src/core/app.rs")
        base = self.git("rev-parse", "HEAD").stdout.strip()
        self.commit_files("README.md")
        self.assertEqual(self.selection(base=base), ("false", "false"))
        self.assertEqual(self.selection(), ("true", "false"))

    def test_the_weekly_schedule_needs_no_diff(self) -> None:
        self.assertEqual(self.selection(event="schedule"), ("false", "false"))
        self.assertEqual(self.selection(event="schedule", base=None), ("false", "false"))
        self.commit_files("src/shell/qml/Main.qml", "build/check.sh")
        result = self.run_script(event="schedule")
        self.assertEqual(result.selection, ("false", "false"))
        self.assertNotIn("Changed files", result.stdout)

    def test_every_other_event_runs_everything(self) -> None:
        for event in ("push", "workflow_dispatch", "merge_group", "release", "", None):
            with self.subTest(event=event):
                self.assertEqual(self.selection(event=event), ("true", "true"))
                self.assertEqual(self.selection(event=event, base=None), ("true", "true"))

    def test_a_pull_request_without_a_known_base_runs_everything_and_warns(self) -> None:
        for base in (None, "", "unknown", "0" * 40, "1" * 40, self.base[:7] + "zz"):
            with self.subTest(base=base):
                result = self.run_script(base=base)
                self.assertEqual(result.selection, ("true", "true"))
                self.assertIn("not available, running everything", result.stderr)
                self.assertNotIn("Changed files", result.stdout)

    def test_a_known_base_does_not_warn(self) -> None:
        self.commit_files("README.md")
        self.assertEqual(self.run_script().stderr, "")

    def test_the_output_file_gets_the_two_lines_appended(self) -> None:
        self.commit_files("src/shell/qml/Main.qml")
        self.output.write_text("earlier=1\n", encoding="utf-8")
        self.assertEqual(self.run_script().outputs, ["earlier=1", "code=true", "packaging=true"])
        self.assertEqual(self.run_script().outputs, ["earlier=1", "code=true", "packaging=true", "code=true", "packaging=true"])

    def test_the_output_file_for_every_outcome(self) -> None:
        for paths, expected in (
            (["README.md"], ["code=false", "packaging=false"]),
            (["src/core/app.rs"], ["code=true", "packaging=false"]),
            (["po/it.po"], ["code=true", "packaging=true"]),
        ):
            with self.subTest(paths=paths):
                self.reset()
                self.commit_files(*paths)
                self.output.unlink(missing_ok=True)
                self.assertEqual(self.run_script().outputs, expected)

    def test_without_an_output_file_the_values_go_to_stdout(self) -> None:
        self.commit_files("src/core/app.rs")
        result = self.run_script(to_file=False)
        self.assertEqual(result.stdout.splitlines()[-3:], ["code=true", "packaging=false", "code=true packaging=false"])

    def test_the_log_lists_the_changed_files_and_ends_with_the_summary(self) -> None:
        self.commit_files("README.md", "src/core/app.rs")
        lines = self.run_script().stdout.splitlines()
        self.assertEqual(lines, ["Changed files:", "  README.md", "  src/core/app.rs", "code=true packaging=false"])

    def test_names_with_spaces_and_unicode(self) -> None:
        for path, expected in (
            ("docs/Guida rapida.md", ("false", "false")),
            ("docs/Guida è così.md", ("false", "false")),
            ("docs/è.md", ("false", "false")),
            ("src/core/file con spazi.rs", ("true", "false")),
            ("src/core/è.rs", ("true", "false")),
            ("src/shell/qml/Pagina è.qml", ("true", "true")),
            ("po/日本語.po", ("true", "true")),
            ("data/icône hicolor.svg", ("true", "true")),
            (" leading space.rs", ("true", "false")),
        ):
            with self.subTest(path=path):
                self.reset()
                self.commit_files(path)
                self.assertEqual(self.selection(), expected)

    def test_a_unicode_name_is_logged_unquoted(self) -> None:
        self.commit_files("docs/è.md")
        self.assertIn("  docs/è.md", self.run_script().stdout.splitlines())

    def test_the_script_only_reads_the_environment(self) -> None:
        """Arguments are ignored: the workflow passes event data through env: only."""
        self.commit_files("README.md")
        env = self.environment()
        env.update(EVENT_NAME="pull_request", BASE_SHA=self.base, GITHUB_OUTPUT=str(self.output))
        subprocess.run(["sh", str(SCRIPT), "push", "unknown"], cwd=self.repo, env=env, text=True, capture_output=True, check=True, timeout=15)
        self.assertEqual(self.output.read_text(encoding="utf-8").splitlines(), ["code=false", "packaging=false"])


if __name__ == "__main__":
    unittest.main()
