package com.intellij.openapi.vfs;
import java.io.File;
public class VirtualFile {public final File file;public VirtualFile(File value){file=value;}public String getPath(){return file.getPath();}}
