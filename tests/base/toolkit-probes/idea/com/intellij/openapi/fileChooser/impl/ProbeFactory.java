package com.intellij.openapi.fileChooser.impl;
import com.intellij.openapi.fileChooser.*;
public class ProbeFactory {
 public FileChooserDialog create(FileChooserDescriptor descriptor){return (project,selected)->{throw new AssertionError("Linux framework chooser was called");};}
 public FileSaverDialog createSave(FileSaverDescriptor descriptor){return (directory,name)->{throw new AssertionError("Linux framework Save was called");};}
}
