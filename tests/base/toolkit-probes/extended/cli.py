# platform: host-agnostic -- runs in the Linux guest or its build
import subprocess,sys
from pathlib import Path
helper=sys.argv[1]
for mode in ('save','multiple','directory','cancel'):
    title='Porthole probe: '+mode
    if helper=='zenity':
        command=['zenity','--file-selection','--title='+title]
        if mode=='save':command+=['--save','--filename=synthetic.txt','--confirm-overwrite']
        elif mode=='multiple':command+=['--multiple','--separator=|']
        elif mode=='directory':command+=['--directory']
    else:
        command=['kdialog','--title',title,'--getsavefilename' if mode=='save' else '--getexistingdirectory' if mode=='directory' else '--getopenfilename','.']
        if mode=='multiple':command+=['--multiple','--separate-output']
    result=subprocess.run(command,capture_output=True,text=True)
    if mode=='cancel':assert result.returncode==1,(result.returncode,result.stderr)
    else:
        assert result.returncode==0,(result.returncode,result.stderr)
        files=result.stdout.rstrip('\n').split('|' if helper=='zenity' else '\n') if mode=='multiple' else [result.stdout.rstrip('\n')]
        assert len(files)==(2 if mode=='multiple' else 1),files
        assert all(file.startswith('/Mac/') for file in files),files
        if mode=='directory':assert Path(files[0]).is_dir()
        if mode=='save':Path(files[0]).write_bytes(b'synthetic CLI save\n')
print('PASS '+helper+' native Save/multiple/directory/cancel and output contracts',flush=True)
