import java.awt.FileDialog;
import java.awt.Frame;
import java.io.File;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import javax.swing.JFileChooser;
import javax.swing.SwingUtilities;

public class JavaChoosers {
    public static void main(String[] args) throws Exception {
        SwingUtilities.invokeAndWait(() -> {
            try {
                Frame parent=new Frame("Synthetic Java chooser");parent.setSize(320,180);parent.setVisible(true);
                File selected;
                if(args[0].equals("swing")) {
                    JFileChooser chooser=new JFileChooser();chooser.setDialogTitle("Synthetic Swing Open");chooser.setAccessory(new javax.swing.JComboBox<String>());
                    if(chooser.showOpenDialog(parent)!=JFileChooser.APPROVE_OPTION)throw new AssertionError("canceled");
                    selected=chooser.getSelectedFile();
                } else {
                    FileDialog chooser=new FileDialog(parent,"Synthetic AWT Open",FileDialog.LOAD);chooser.setVisible(true);
                    if(chooser.getFile()==null)throw new AssertionError("canceled");
                    selected=new File(chooser.getDirectory(),chooser.getFile());
                    if(chooser.getFiles().length!=1)throw new AssertionError("getFiles mismatch");
                    chooser.dispose();
                }
                if(!selected.getPath().startsWith("/Mac/"))throw new AssertionError("unmapped path");
                if(!new String(Files.readAllBytes(selected.toPath()),StandardCharsets.UTF_8).equals("host fixture\n"))throw new AssertionError("file I/O mismatch");
                System.out.println("PASS Java "+args[0]+" chooser and live file I/O");parent.dispose();
            } catch(Exception error){throw new RuntimeException(error);}
        });
        System.exit(0);
    }
}
