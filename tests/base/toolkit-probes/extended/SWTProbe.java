import org.eclipse.swt.SWT;
import org.eclipse.swt.widgets.*;
import java.io.File;
import java.nio.file.Files;
import java.util.*;
public class SWTProbe {
 public static void main(String[]args)throws Exception {
  Display display=new Display();Shell parent=new Shell(display);parent.setText("Synthetic SWT chooser contracts");parent.setSize(320,180);parent.open();
  try {
   for(String mode:new String[]{"save","multiple","directory","cancel"}) {
    System.out.println("Begin SWT "+mode);java.util.List<File> files=new ArrayList<File>();String title="Porthole probe: "+mode;
    if(mode.equals("directory")){DirectoryDialog dialog=new DirectoryDialog(parent);dialog.setText(title);String file=dialog.open();if(file!=null)files.add(new File(file));}
    else {FileDialog dialog=new FileDialog(parent,(mode.equals("save")?SWT.SAVE:SWT.OPEN)|(mode.equals("multiple")?SWT.MULTI:0));dialog.setText(title);dialog.setFilterExtensions(new String[]{"*.txt","*"});dialog.setFilterNames(new String[]{"Text","All"});
     String file=dialog.open();if(file!=null)for(String name:dialog.getFileNames())files.add(new File(dialog.getFilterPath(),name));
    }
    if(files.size()!=(mode.equals("cancel")?0:mode.equals("multiple")?2:1))throw new AssertionError("wrong count "+mode+" "+files.size());
    for(File file:files)if(!file.getPath().startsWith("/Mac/"))throw new AssertionError("unmapped path");
    if(mode.equals("save"))Files.write(files.get(0).toPath(),"synthetic SWT save\n".getBytes("UTF-8"));
    if(mode.equals("directory")&&!files.get(0).isDirectory())throw new AssertionError("not directory");
   }
   System.out.println("PASS SWT Save/multiple/directory/cancel contracts");
  }finally{parent.dispose();display.dispose();}
 }
}
