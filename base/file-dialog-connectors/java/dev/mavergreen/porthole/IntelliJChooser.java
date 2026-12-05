package dev.mavergreen.porthole;

import java.io.File;
import java.lang.reflect.*;
import java.util.*;

/** Adapt public chooser factory interfaces, independent of concrete IDE UI classes. */
public final class IntelliJChooser {
    private static final String DESCRIPTOR="com.intellij.openapi.fileChooser.FileChooserDescriptor";

    private static Object call(Object target,String name) throws ReflectiveOperationException {
        return target.getClass().getMethod(name).invoke(target);
    }
    public static Object wrap(final Object target,final Object descriptor,String interfaceName) {
        if(target==null||descriptor==null)return target;
        try {
            final ClassLoader loader=target.getClass().getClassLoader();
            Class<?> contract=Class.forName(interfaceName,false,loader);
            if(!contract.isInterface()||!contract.isInstance(target))return target;
            // An action may override chooser rules on a package-private descriptor.
            // Public base methods remain callable and dispatch to those overrides.
            final Class<?> descriptorApi=Class.forName(DESCRIPTOR,false,loader);
            if(!descriptorApi.isInstance(descriptor)
                    || Boolean.TRUE.equals(optional(descriptorApi,descriptor,"isForcedToUseIdeaFileChooser")))return target;
            descriptorApi.getMethod("isChooseFiles");
            descriptorApi.getMethod("isChooseFolders");
            descriptorApi.getMethod("isChooseMultiple");
            return Proxy.newProxyInstance(loader,new Class<?>[]{contract},(proxy,method,args) -> {
                if(method.getName().equals("equals")&&args!=null&&args.length==1&&proxy==args[0])return true;
                if(method.getName().equals("choose")||method.getName().equals("save"))return choose(target,descriptorApi,descriptor,method,args==null?new Object[0]:args,loader);
                try{return method.invoke(target,args);}catch(InvocationTargetException error){throw error.getCause();}
            });
        } catch(ReflectiveOperationException|IllegalArgumentException unsupported) {return target;}
    }
    private static Object optional(Class<?> api,Object object,String name) {
        try{return api.getMethod(name).invoke(object);}catch(ReflectiveOperationException missing){return null;}
    }
    private static Object optional(Object object,String name) {
        try{return call(object,name);}catch(ReflectiveOperationException missing){return null;}
    }
    private static Object localFile(File file,ClassLoader loader) throws ReflectiveOperationException {
        Class<?> system=Class.forName("com.intellij.openapi.vfs.LocalFileSystem",true,loader);
        Object instance=system.getMethod("getInstance").invoke(null);
        return system.getMethod("refreshAndFindFileByIoFile",File.class).invoke(instance,file);
    }
    private static void dispose(Object target,ClassLoader loader) {
        try {
            Class<?> disposable=Class.forName("com.intellij.openapi.Disposable",false,loader);
            if(disposable.isInstance(target))Class.forName("com.intellij.openapi.util.Disposer",true,loader).getMethod("dispose",disposable).invoke(null,target);
        } catch(ReflectiveOperationException missing) { /* Interfaces need not be disposable. */ }
    }
    private static List<Object> validate(Class<?> descriptorApi,Object descriptor,List<File> files,ClassLoader loader) throws ReflectiveOperationException {
        Class<?> vf=Class.forName("com.intellij.openapi.vfs.VirtualFile",false,loader);
        List<Object> selected=new ArrayList<Object>();
        for(File file:files) {
            Object virtual=localFile(file,loader);if(virtual==null)return null;
            try {if(!Boolean.TRUE.equals(descriptorApi.getMethod("isFileSelectable",vf).invoke(descriptor,virtual)))return null;}
            catch(NoSuchMethodException noPredicate) { /* Older descriptors still declare selection kinds. */ }
            Object roots=optional(descriptorApi,descriptor,"getRoots");
            if(roots instanceof Collection && !((Collection<?>)roots).isEmpty()) {
                boolean inside=false;
                for(Object root:(Collection<?>)roots) {
                    Object path=optional(root,"getPath");
                    if(path instanceof String && file.toPath().toAbsolutePath().normalize().startsWith(new File((String)path).toPath().toAbsolutePath().normalize()))inside=true;
                }
                if(!inside)return null;
            }
            selected.add(virtual);
        }
        Object array=Array.newInstance(vf,selected.size());for(int i=0;i<selected.size();i++)Array.set(array,i,selected.get(i));
        try {descriptorApi.getMethod("validateSelectedFiles",array.getClass()).invoke(descriptor,array);}
        catch(NoSuchMethodException noValidator) { /* Optional descriptor extension. */ }
        return selected;
    }
    private static Object choose(Object target,Class<?> descriptorApi,Object descriptor,Method method,Object[] args,ClassLoader loader) throws Throwable {
        boolean save=method.getName().equals("save");
        boolean files=Boolean.TRUE.equals(descriptorApi.getMethod("isChooseFiles").invoke(descriptor));
        boolean folders=Boolean.TRUE.equals(descriptorApi.getMethod("isChooseFolders").invoke(descriptor));
        boolean multiple=Boolean.TRUE.equals(descriptorApi.getMethod("isChooseMultiple").invoke(descriptor));
        Map<String,String> options=new LinkedHashMap<String,String>();
        options.put("multiple",String.valueOf(multiple));options.put("choose_files",String.valueOf(files));options.put("choose_directories",String.valueOf(folders));options.put("directory",String.valueOf(folders&&!files));
        for(Object argument:args) {
            if(argument instanceof String && save && !((String)argument).isEmpty())options.put("current_name",ChooserBridge.quote(new File((String)argument).getName()));
            else if(argument!=null && !argument.getClass().isArray()) {
                Object path=argument instanceof java.nio.file.Path?argument.toString():optional(argument,"getPath");
                if(path instanceof String)options.put("current_folder",ChooserBridge.quote((String)path));
            }
        }
        Object extensionFilter=optional(descriptorApi,descriptor,"getExtensionFilter");
        if(extensionFilter!=null) {
            Object label=optional(extensionFilter,"getFirst"), extensions=optional(extensionFilter,"getSecond");
            if(label instanceof String && extensions instanceof Collection) {
                List<String> rules=new ArrayList<String>();
                for(Object extension:(Collection<?>)extensions)if(extension instanceof String && !((String)extension).isEmpty())rules.add("[0,"+ChooserBridge.quote("*."+extension)+"]");
                if(!rules.isEmpty())options.put("filters","[["+ChooserBridge.quote((String)label)+",["+String.join(",",rules)+"]]]");
            }
        }
        Object titleValue=optional(descriptorApi,descriptor,"getTitle");String title=titleValue instanceof String?(String)titleValue:(save?"Save":"Open");
        Class<?> vf=Class.forName("com.intellij.openapi.vfs.VirtualFile",false,loader);
        try {
            for(;;) {
                ChooserBridge.Result result=ChooserBridge.choose(save?"SaveFile":"OpenFile",title,options);
                if(save) {
                    if(result.response!=0)return null;
                    return method.getReturnType().getConstructor(File.class).newInstance(result.files.get(0));
                }
                List<Object> selected=Collections.emptyList();
                if(result.response==0) {
                    try{selected=validate(descriptorApi,descriptor,result.files,loader);}catch(InvocationTargetException rejected){continue;}
                    if(selected==null)continue;
                }
                if(method.getReturnType().isArray()) {
                    Object array=Array.newInstance(vf,selected.size());for(int i=0;i<selected.size();i++)Array.set(array,i,selected.get(i));return array;
                }
                // PathChooserDialog's callback API; callback is not invoked on
                // cancellation unless it explicitly exposes cancelled().
                for(Object argument:args)if(argument!=null) {
                    Method callback=null;
                    if(selected.isEmpty()) {
                        try{callback=argument.getClass().getMethod("cancelled");}catch(NoSuchMethodException missing){}
                        if(callback!=null){callback.setAccessible(true);callback.invoke(argument);break;}
                    } else {
                        for(Method candidate:argument.getClass().getMethods())if((candidate.getName().equals("consume")||candidate.getName().equals("accept"))&&candidate.getParameterTypes().length==1){callback=candidate;break;}
                        if(callback!=null){callback.setAccessible(true);callback.invoke(argument,selected);break;}
                    }
                }
                return null;
            }
        } finally {dispose(target,loader);}
    }
}
