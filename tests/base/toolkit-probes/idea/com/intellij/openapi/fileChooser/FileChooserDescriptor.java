package com.intellij.openapi.fileChooser;
import java.util.*;
import com.intellij.openapi.vfs.VirtualFile;
public class FileChooserDescriptor {
 public boolean isChooseFiles(){return true;}public boolean isChooseFolders(){return false;}public boolean isChooseMultiple(){return false;}
 public boolean isForcedToUseIdeaFileChooser(){return false;}
 public String getTitle(){return "Synthetic IntelliJ Open";}public List<VirtualFile> getRoots(){return Collections.emptyList();}
 public boolean isFileSelectable(VirtualFile file){return file.file.exists();}
 public void validateSelectedFiles(VirtualFile[] files){if(files.length!=1)throw new IllegalArgumentException("one file required");}
}
