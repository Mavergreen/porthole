#!/usr/bin/env python3
# platform: host-agnostic -- runs in the Linux guest or its build
import contextlib
import importlib.machinery
import importlib.util
import os
import io
import json
from pathlib import Path
import subprocess
import unittest
from unittest.mock import patch

loader=importlib.machinery.SourceFileLoader('kdialog_adapter',os.environ.get('PORTHOLE_KDIALOG_SOURCE',str(Path(__file__).resolve().parents[2]/'base/file-dialog-connectors/kdialog')))
spec=importlib.util.spec_from_loader(loader.name,loader);adapter=importlib.util.module_from_spec(spec);loader.exec_module(adapter)
class KDialogContract(unittest.TestCase):
    def run_choice(self,args,payload,code=0):
        output=io.StringIO()
        with patch.object(adapter.subprocess,'run',return_value=subprocess.CompletedProcess([],code,json.dumps(payload),'dictionary')) as run,contextlib.redirect_stdout(output):
            status=adapter.choose(args)
        return status,output.getvalue(),json.loads(run.call_args_list[0].kwargs['input'])
    def test_non_file_modes_forward_exactly(self):
        args=['--title','A title','--yesno','Literal $(command) and spaces']
        with patch.object(adapter.os,'execv',side_effect=RuntimeError('forward')) as execute:
            with self.assertRaises(RuntimeError):adapter.choose(args)
        execute.assert_called_once_with('/usr/bin/kdialog',['/usr/bin/kdialog',*args])
    def test_option_value_cannot_select_file_mode(self):
        args=['--title','--getopenfilename','--yesno','Continue?']
        with patch.object(adapter.os,'execv',side_effect=RuntimeError('forward')) as execute:
            with self.assertRaises(RuntimeError):adapter.choose(args)
        execute.assert_called_once_with('/usr/bin/kdialog',['/usr/bin/kdialog',*args])
    def test_multiple_vendor_output(self):
        status,output,request=self.run_choice(['--getopenfilename','--multiple','--title','Files'],{'response':0,'files':['/Mac/one file','/Mac/two"quotes']})
        self.assertEqual((status,output),(0,'/Mac/one file /Mac/two"quotes \n'))
        self.assertTrue(request['options']['multiple'])
    def test_separate_output_and_filter(self):
        status,output,request=self.run_choice(['--getopenfilename','.','*.txt|Text','--multiple','--separate-output'],{'response':0,'files':['/Mac/one','/Mac/two']})
        self.assertEqual((status,output),(0,'/Mac/one\n/Mac/two\n'))
        self.assertEqual(request['options']['filters'],[['Text',[[0,'*.txt']]]])
    def test_cancel_has_no_stdout(self):
        status,output,_=self.run_choice(['--getsavefilename'],{'response':1,'files':[]})
        self.assertEqual((status,output),(1,''))
    def test_url_and_save_filename(self):
        status,output,request=self.run_choice(['--getsaveurl','/Mac/new file.txt'],{'response':0,'files':['/Mac/new file.txt']})
        self.assertEqual((status,output),(0,''))
        self.assertEqual(request['options']['current_name'],'new file.txt')
    def test_failure_has_no_stdout(self):
        status,output,_=self.run_choice(['--getopenfilename'],{'response':2,'files':[]},1)
        self.assertEqual((status,output),(2,''))
    def test_unknown_file_option_is_explicit(self):
        with self.assertRaisesRegex(ValueError,'unsupported'):
            adapter.choose(['--getopenfilename','--imaginary'])
    def test_remote_location_is_explicit(self):
        with self.assertRaisesRegex(ValueError,'remote'):
            adapter.choose(['--getopenurl','sftp://remote/file'])
if __name__=='__main__':unittest.main()
