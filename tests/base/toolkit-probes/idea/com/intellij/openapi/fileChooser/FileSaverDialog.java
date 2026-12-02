package com.intellij.openapi.fileChooser;
import java.nio.file.Path;
import com.intellij.openapi.vfs.VirtualFileWrapper;
public interface FileSaverDialog {VirtualFileWrapper save(Path directory,String name);}
