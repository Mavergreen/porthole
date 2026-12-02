package com.intellij.openapi.vfs;
import java.io.File;
public class LocalFileSystem {private static final LocalFileSystem INSTANCE=new LocalFileSystem();public static LocalFileSystem getInstance(){return INSTANCE;}public VirtualFile refreshAndFindFileByIoFile(File file){return file.exists()?new VirtualFile(file):null;}}
