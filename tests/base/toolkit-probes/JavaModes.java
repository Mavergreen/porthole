import java.awt.*;
import java.io.File;
import java.nio.file.*;
import javax.swing.*;
public class JavaModes {
 public static void main(String[] args)throws Exception {
  final Throwable[] failure={null};
  SwingUtilities.invokeAndWait(()->{
   Frame parent=new Frame("Synthetic Java mode contracts");parent.setSize(320,180);parent.setVisible(true);
   try {
    for(String mode:new String[]{"save","multiple","directory","cancel"}) {
     if(args[0].equals("awt")&&mode.equals("directory"))continue;
     File[] files;
     if(args[0].equals("swing")) {
      JFileChooser chooser=new JFileChooser();chooser.setDialogTitle("Porthole probe: "+mode);
      chooser.setMultiSelectionEnabled(mode.equals("multiple"));
      if(mode.equals("directory"))chooser.setFileSelectionMode(JFileChooser.DIRECTORIES_ONLY);
      int result=mode.equals("save")?chooser.showSaveDialog(parent):chooser.showOpenDialog(parent);
      files=result==JFileChooser.APPROVE_OPTION?(mode.equals("multiple")?chooser.getSelectedFiles():new File[]{chooser.getSelectedFile()}):new File[0];
     } else {
      FileDialog chooser=new FileDialog(parent,"Porthole probe: "+mode,mode.equals("save")?FileDialog.SAVE:FileDialog.LOAD);
      chooser.setMultipleMode(mode.equals("multiple"));chooser.setVisible(true);files=chooser.getFiles();chooser.dispose();
     }
     if(files.length!=(mode.equals("cancel")?0:mode.equals("multiple")?2:1))throw new AssertionError("bad count "+mode+" "+files.length);
     for(File file:files)if(!file.getPath().startsWith("/Mac/"))throw new AssertionError("unmapped result");
     if(mode.equals("save"))Files.write(files[0].toPath(),"synthetic Java save\n".getBytes("UTF-8"));
     if(mode.equals("directory")&&!files[0].isDirectory())throw new AssertionError("not directory");
    }
   }catch(Throwable error){failure[0]=error;}finally{parent.dispose();}
  });
  if(failure[0]!=null){failure[0].printStackTrace();System.exit(1);}
  System.out.println("PASS Java "+args[0]+" Save/multiple/directory(if supported)/cancel contracts");System.exit(0);
 }
}
