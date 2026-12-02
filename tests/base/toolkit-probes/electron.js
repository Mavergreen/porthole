const {app, BrowserWindow, dialog} = require('electron');
const fs = require('fs');
app.whenReady().then(async () => {
  const win = new BrowserWindow({width:320,height:180,show:true});
  const result = await dialog.showSaveDialog(win, {title:'Synthetic Electron Save',defaultPath:'/Mac/private/tmp/porthole-mac-conformance.g15xk45w/electron-result.pdf',showsTagField:false});
  if (result.canceled || !result.filePath.startsWith('/Mac/')) throw new Error('No mapped destination');
  fs.writeFileSync(result.filePath, 'synthetic Electron save\n');
  if (fs.readFileSync(result.filePath,'utf8') !== 'synthetic Electron save\n') throw new Error('File I/O mismatch');
  console.log('PASS Electron dialog.showSaveDialog and live file I/O');
  app.exit(0);
}).catch(error => {console.error(error);app.exit(1);});
