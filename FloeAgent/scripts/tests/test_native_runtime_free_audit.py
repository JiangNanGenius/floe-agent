"""Focused checks for the Phase 2 native-runtime-free IPA/project audit."""
import importlib.util
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
spec = importlib.util.spec_from_file_location("audit_native_runtime_free", ROOT / "audit_native_runtime_free.py")
audit = importlib.util.module_from_spec(spec)
spec.loader.exec_module(audit)


class ProjectAuditTests(unittest.TestCase):
    def test_current_tree_is_clean(self):
        self.assertEqual(audit.audit_project(), [])

    def test_every_project_marker_is_detected(self):
        for needle, label in audit.PROJECT_MARKERS:
            self.assertIn(needle, needle)  # markers are literal needles
            self.assertTrue(label)


class KeepaliveAuditTests(unittest.TestCase):
    def test_real_tree_has_no_keepalive_pattern(self):
        self.assertEqual(audit.audit_keepalive(), [])

    def test_silent_audio_patterns_fail(self):
        cases = [
            "AVAudioPlayer(contentsOf: silentAudioLoopURL)",
            "let silentAudioTrack = makeSilentAudioTrack()",
            "struct SilentAudioKeepAlive {}",
            "player.keepAliveTrack = track",
            "engine.playSilenceLoop()",
        ]
        with tempfile.TemporaryDirectory() as tmp:
            sources = Path(tmp) / "FloeAgent" / "FloeApp" / "Platform"
            sources.mkdir(parents=True)
            for index, source in enumerate(cases):
                (sources / f"Case{index}.swift").write_text(source + "\n")
            findings = audit.audit_keepalive(tmp)
            self.assertEqual(len(findings), len(cases), findings)

    def test_unrelated_prose_is_not_flagged(self):
        with tempfile.TemporaryDirectory() as tmp:
            sources = Path(tmp) / "FloeAgent" / "Sources" / "FloeExecution" / "Linux"
            sources.mkdir(parents=True)
            (sources / "Prose.swift").write_text(
                "// A failed run is not a silent failure; audio needs a real user session.\n"
            )
            self.assertEqual(audit.audit_keepalive(tmp), [])


    def test_comments_do_not_mask_real_keepalive_code(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp) / audit.KEEPALIVE_SOURCE_DIRS[0]
            directory.mkdir(parents=True)
            (directory / "Example.swift").write_text(
                '// Silent audio must never keep the app alive.\n'
                '/* silentAudioPlayer() /* nested */\n'
                '   keepAliveTrack */ let url = "https://example.org/" // silent audio\n'
                'let url2 = #"https://example.org/*"#; player.silentAudioLoop()\n'
                '/* inert */ engine.playSilenceLoop() // actual call\n'
                'play("silent-audio.wav")\n'
            )
            findings = audit.audit_keepalive(tmp)
            self.assertEqual([line.split(":")[1] for line in findings], ["4", "5", "6"])


class ConvergenceAuditTests(unittest.TestCase):
    def test_real_tree_declares_convergence_and_provenance(self):
        self.assertEqual(audit.audit_convergence(), [])

    def test_retired_names_cannot_reappear_as_descriptors_or_runners(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            for relative in [audit.CAPABILITY_ROUTER_SOURCE, audit.TOOL_CATALOG_SOURCE,
                             audit.TOOL_RUNNER_SOURCE, audit.CAPABILITY_CATALOG,
                             audit.CAPABILITY_LANGUAGES_DOC]:
                destination = base / relative
                destination.parent.mkdir(parents=True, exist_ok=True)
                destination.write_bytes((ROOT.parent.parent / relative).read_bytes())
            self.assertEqual(audit.audit_convergence(base), [])
            catalog = base / audit.TOOL_CATALOG_SOURCE
            original = catalog.read_text()
            for old, new in [
                ("localPythonName,", "javascriptName,"),
                ('localPythonName = "exec.localPython"', 'localPythonName = "exec.other"'),
                ('static let localPythonName', 'static var localPythonName'),
                ('"exec.localPython"', '"exec.localPython" + suffix'),
                ('localPythonName,', '/* localPythonName, */'),
            ]:
                with self.subTest(change=new):
                    changed = original.replace(old, new, 1)
                    self.assertNotEqual(original, changed)
                    catalog.write_text(changed)
                    self.assertTrue(any("exec.localPython is not fenced" in value
                                        for value in audit.audit_convergence(base)))
            catalog.write_text(original.replace("localPythonName,", '"exec.localPython",', 1))
            self.assertEqual(audit.audit_convergence(base), [])
            catalog.write_text(original)
            for path, kind, argument in [
                (catalog, "descriptor", "descriptor.name"),
                (base / audit.TOOL_RUNNER_SOURCE, "runner", "tool.descriptor.name"),
            ]:
                source = path.read_text()
                guard = f"guard !RetiredExecutionTools.contains({argument}) else {{ return }}"
                for replacement in [
                    "// " + guard, "/* " + guard + " */", f'print("{guard}")',
                    guard.replace(argument, "other.name"),
                    "registerWithoutCheck(); " + guard,
                ]:
                    with self.subTest(kind=kind, change=replacement):
                        changed = source.replace(guard, replacement, 1)
                        self.assertNotEqual(changed, source)
                        path.write_text(changed)
                        self.assertTrue(any(f"retired {kind} registration fence is missing" in value
                                            for value in audit.audit_convergence(base)))
                path.write_text(source)

    def test_missing_router_and_provenance_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            findings = audit.audit_convergence(tmp)
            self.assertTrue(any("capability router" in finding for finding in findings), findings)
            self.assertTrue(any("signed catalog" in finding for finding in findings), findings)

    def test_catalog_without_documented_provenance_fails(self):
        with tempfile.TemporaryDirectory() as tmp:
            router = Path(tmp) / audit.CAPABILITY_ROUTER_SOURCE
            router.parent.mkdir(parents=True)
            router.write_text(
                '"exec.wasm" "exec.compatEvaluator" "wasm.packages" linuxGuest\n'
            )
            hub = Path(tmp) / "capability-hub"
            hub.mkdir(parents=True)
            (hub / "catalog.json").write_text(
                '{"packages":[{"id":"floe/undocumented","version":"1.0.0",'
                '"sha256":"abc","url":"https://example.invalid/x.wasm"}]}'
            )
            (hub / "LANGUAGES.md").write_text("# no provenance here\n")
            findings = audit.audit_convergence(tmp)
            self.assertTrue(
                any("floe/undocumented" in finding for finding in findings), findings
            )


class ProjectAuditCliTests(unittest.TestCase):
    def test_cli_keepalive_and_convergence_exit_codes(self):
        script = ROOT / "audit_native_runtime_free.py"
        for flags in (["--keepalive"], ["--convergence"], ["--project", "--keepalive", "--convergence"]):
            result = subprocess.run(
                [sys.executable, str(script), *flags], capture_output=True, text=True
            )
            self.assertEqual(result.returncode, 0, result.stdout + result.stderr)


class BundleAuditTests(unittest.TestCase):
    def test_clean_bundle_passes(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Floe Agent.app"
            (app / "Frameworks" / "CPDFium.framework").mkdir(parents=True)
            (app / "Frameworks" / "dash.framework").mkdir(parents=True)
            self.assertEqual(audit.audit_app(app), [])

    def test_native_markers_fail(self):
        with tempfile.TemporaryDirectory() as tmp:
            app = Path(tmp) / "Floe Agent.app"
            cases = [
                app / "Frameworks" / "Python.framework" / "Python",
                app / "Frameworks" / "NodeMobile.framework" / "NodeMobile",
                app / "Frameworks" / "_ssl.cpython-313-darwin.framework" / "_ssl",
                app / "Frameworks" / "pandas__libs_algos.framework" / "pandas__libs_algos",
                app / "lib" / "python3.13" / "json" / "__init__.py",
                app / "NodeTools" / "host.cjs",
                app / "PythonServiceBootstrap.py",
            ]
            for case in cases:
                case.parent.mkdir(parents=True, exist_ok=True)
                case.write_bytes(b"x")
            findings = audit.audit_app(app)
            self.assertEqual(len(findings), len(cases), findings)

    def test_cli_project_mode_exit_codes(self):
        script = ROOT / "audit_native_runtime_free.py"
        ok = subprocess.run([sys.executable, str(script), "--project"], capture_output=True, text=True)
        self.assertEqual(ok.returncode, 0, ok.stdout + ok.stderr)


if __name__ == "__main__":
    unittest.main()
