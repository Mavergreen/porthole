# platform: host-agnostic -- runs in the Linux guest or its build
import importlib.machinery
import importlib.util
from pathlib import Path
import shutil
import subprocess
import tempfile
import unittest

path=Path(__file__).resolve().parents[2]/'base/porthole-file-dialog'
loader=importlib.machinery.SourceFileLoader('porthole_file_dialog_client',str(path))
spec=importlib.util.spec_from_loader(loader.name,loader); m=importlib.util.module_from_spec(spec);loader.exec_module(m)
class TclResults(unittest.TestCase):
    def test_result_round_trips_through_tcl_without_evaluating_filenames(self):
        files=['/Mac/tmp/naïve name.pdf','/Mac/tmp/{a} [error injected] $x;"\\.txt','/Mac/tmp/line\nbreak.txt']
        result=m.tcl_result(0,files,'PDF')
        tcl=shutil.which('tclsh')
        if not tcl:self.skipTest('Tcl parser required')
        with tempfile.TemporaryDirectory() as directory:
            script=Path(directory)/'roundtrip.tcl'
            script.write_text('lassign [lindex $argv 0] response files filter\nif {$response != 0 || $filter ne "PDF" || [llength $files] != [llength $argv]-1} {exit 1}\nset i 1\nforeach file $files {if {$file ne [lindex $argv $i]} {exit 2}; incr i}\n')
            outcome=subprocess.run([tcl,str(script),result,*files],capture_output=True)
            self.assertEqual(outcome.returncode,0,outcome.stderr)
class JavaResults(unittest.TestCase):
    def test_java_result_encodes_each_path_without_line_or_command_injection(self):
        import base64
        files=['/Mac/tmp/a\nb.txt','/Mac/tmp/naïve [literal].pdf']
        lines=m.base64_result(0,files,'PDF',[]).splitlines()
        self.assertEqual(lines[0],'0')
        self.assertEqual([base64.b64decode(line[2:]).decode() for line in lines if line.startswith('P ')],files)
        self.assertEqual([base64.b64decode(line[2:]).decode() for line in lines if line.startswith('F ')],['PDF'])
if __name__=='__main__':unittest.main()
