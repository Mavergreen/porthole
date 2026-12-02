package com.intellij.openapi.fileChooser;
import com.intellij.openapi.vfs.VirtualFile;
public interface FileChooserDialog {VirtualFile[] choose(Object project,VirtualFile... selected);}
