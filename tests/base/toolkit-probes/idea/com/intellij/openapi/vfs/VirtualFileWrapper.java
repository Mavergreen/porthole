package com.intellij.openapi.vfs;
import java.io.File;
public class VirtualFileWrapper {private final File file;public VirtualFileWrapper(File file){this.file=file;}public File getFile(){return file;}}
