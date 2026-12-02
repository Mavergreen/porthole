import javafx.application.Application;
import javafx.application.Platform;
import javafx.stage.*;
import java.io.File;
import java.nio.file.Files;
import java.util.*;
public class JavaFXProbe extends Application {
 public void start(Stage parent) {
  parent.setTitle("Synthetic JavaFX chooser contracts");parent.setWidth(320);parent.setHeight(180);parent.show();
  Platform.runLater(()->{
   try {
    for(String mode:new String[]{"save","multiple","directory","cancel"}) {
     System.out.println("Begin JavaFX "+mode);List<File> files=new ArrayList<File>();String title="Porthole probe: "+mode;
     if(mode.equals("directory")){DirectoryChooser dialog=new DirectoryChooser();dialog.setTitle(title);File file=dialog.showDialog(parent);if(file!=null)files.add(file);}
     else {FileChooser dialog=new FileChooser();dialog.setTitle(title);dialog.getExtensionFilters().add(new FileChooser.ExtensionFilter("Text","*.txt"));
      if(mode.equals("multiple")){List<File> chosen=dialog.showOpenMultipleDialog(parent);if(chosen!=null)files.addAll(chosen);}
      else {File chosen=mode.equals("save")?dialog.showSaveDialog(parent):dialog.showOpenDialog(parent);if(chosen!=null)files.add(chosen);}
     }
     if(files.size()!=(mode.equals("cancel")?0:mode.equals("multiple")?2:1))throw new AssertionError("wrong count "+mode+" "+files.size());
     for(File file:files)if(!file.getPath().startsWith("/Mac/"))throw new AssertionError("unmapped path");
     if(mode.equals("save"))Files.write(files.get(0).toPath(),"synthetic JavaFX save\n".getBytes("UTF-8"));
     if(mode.equals("directory")&&!files.get(0).isDirectory())throw new AssertionError("not directory");
    }
    System.out.println("PASS JavaFX Save/multiple/directory/cancel contracts");Platform.exit();
   }catch(Throwable error){error.printStackTrace();System.exit(1);}
  });
 }
 public static void main(String[]args){launch(args);}
}
