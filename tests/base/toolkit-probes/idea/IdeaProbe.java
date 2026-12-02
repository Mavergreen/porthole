import com.intellij.openapi.fileChooser.*;
import com.intellij.openapi.fileChooser.impl.ProbeFactory;
import com.intellij.openapi.vfs.VirtualFile;
import java.awt.Frame;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import javax.swing.SwingUtilities;
public class IdeaProbe {
 public static void main(String[] args)throws Exception {
  SwingUtilities.invokeAndWait(()->{try{
   Frame parent=new Frame("Synthetic IntelliJ API contract");parent.setSize(320,180);parent.setVisible(true);
   if(args.length>0 && args[0].equals("save")) {
    com.intellij.openapi.vfs.VirtualFileWrapper saved=new ProbeFactory().createSave(new FileSaverDescriptor()).save(java.nio.file.Paths.get(System.getenv("PORTHOLE_CHOOSER_FIXTURE")),"idea-result.txt");
    if(saved==null || !saved.getFile().getName().equals("idea-result.txt"))throw new AssertionError("bad save result");
    Files.write(saved.getFile().toPath(),"synthetic IDE save\n".getBytes(StandardCharsets.UTF_8));parent.dispose();System.out.println("PASS IntelliJ Save Path/wrapper contract");return;
   }
   VirtualFile[] selected=new ProbeFactory().create(new FileChooserDescriptor()).choose(null);
   if(selected.length!=1||!selected[0].getPath().startsWith("/Mac/"))throw new AssertionError("bad VirtualFile result");
   if(!new String(Files.readAllBytes(selected[0].file.toPath()),StandardCharsets.UTF_8).equals("host fixture\n"))throw new AssertionError("bad I/O");
   System.out.println("PASS IntelliJ public factory/descriptor/VirtualFile API contract");parent.dispose();
  }catch(Exception error){throw new RuntimeException(error);}});System.exit(0);
 }
}
