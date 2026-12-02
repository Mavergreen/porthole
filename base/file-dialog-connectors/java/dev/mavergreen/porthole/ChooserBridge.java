package dev.mavergreen.porthole;

import java.awt.Component;
import java.awt.EventQueue;
import java.awt.FileDialog;
import java.awt.SecondaryLoop;
import java.awt.Toolkit;
import java.io.*;
import java.lang.reflect.Method;
import java.nio.charset.StandardCharsets;
import java.util.*;
import java.util.concurrent.FutureTask;
import javax.swing.*;
import javax.swing.filechooser.FileNameExtensionFilter;

/** Bootstrap-visible bridge. Paths travel only on the private helper pipes. */
public final class ChooserBridge {
    public static final class Result {
        public int response=2;
        public final List<File> files=new ArrayList<File>();
        public String filter="";
        public final Map<String,String> choices=new HashMap<String,String>();
    }
    public static String quote(String text) {
        StringBuilder out=new StringBuilder("\"");
        for(int i=0;i<text.length();i++) {
            char c=text.charAt(i);
            if(c=='"'||c=='\\')out.append('\\').append(c);
            else if(c<32)out.append(String.format("\\u%04x",(int)c));else out.append(c);
        }
        return out.append('"').toString();
    }
    public static String request(String operation,String title,Map<String,String> options) {
        StringBuilder json=new StringBuilder("{\"operation\":").append(quote(operation)).append(",\"parent\":\"\",\"title\":").append(quote(title)).append(",\"options\":{");
        boolean first=true;
        for(Map.Entry<String,String> entry:options.entrySet()) {
            if(!first)json.append(',');first=false;json.append(quote(entry.getKey())).append(':').append(entry.getValue());
        }
        return json.append("}}").toString();
    }
    private static Result run(String json) {
        Process process=null;
        try {
            String client=System.getenv("PORTHOLE_FILE_DIALOG_CLIENT");if(client==null)client="/usr/local/bin/porthole-file-dialog";
            ProcessBuilder builder=new ProcessBuilder("python3",client,"--direct-base64");
            builder.redirectError(new File("/dev/null"));process=builder.start();
            try(OutputStream input=process.getOutputStream()){input.write(json.getBytes(StandardCharsets.UTF_8));}
            Result result=new Result();
            try(BufferedReader reader=new BufferedReader(new InputStreamReader(process.getInputStream(),StandardCharsets.UTF_8))) {
                String first=reader.readLine();if(first==null)return result;
                result.response=Integer.parseInt(first);
                String line;int bytes=first.length();
                while((line=reader.readLine())!=null) {
                    bytes+=line.length();if(bytes>1048576)throw new IOException("oversized chooser result");
                    if(line.startsWith("P ")) {
                        String path=new String(Base64.getDecoder().decode(line.substring(2)),StandardCharsets.UTF_8);
                        if(!path.startsWith("/Mac/") || path.indexOf('\0')>=0 || Arrays.asList(path.split("/")).contains(".."))throw new IOException("unmapped result");
                        result.files.add(new File(path));
                    } else if(line.startsWith("F ")) result.filter=new String(Base64.getDecoder().decode(line.substring(2)),StandardCharsets.UTF_8);
                    else if(line.startsWith("C ")) {
                        String[] pair=line.substring(2).split(" ",2);
                        if(pair.length==2)result.choices.put(new String(Base64.getDecoder().decode(pair[0]),StandardCharsets.UTF_8),new String(Base64.getDecoder().decode(pair[1]),StandardCharsets.UTF_8));
                    }
                }
            }
            if(process.waitFor()!=0 || (result.response==0 && result.files.isEmpty()))result.response=2;
            return result;
        } catch(Exception unavailable) {
            return new Result();
        } finally {if(process!=null)process.destroy();}
    }
    public static Result choose(final String operation,final String title,final Map<String,String> options) {
        final String json=request(operation,title==null?"":title,options);
        if(!EventQueue.isDispatchThread())return run(json);
        final SecondaryLoop loop=Toolkit.getDefaultToolkit().getSystemEventQueue().createSecondaryLoop();
        FutureTask<Result> task=new FutureTask<Result>(() -> {
            try{return run(json);}finally{EventQueue.invokeLater(() -> loop.exit());}
        });
        Thread worker=new Thread(task,"Porthole native chooser");worker.setDaemon(true);worker.start();loop.enter();
        try{return task.get();}catch(Exception unavailable){return new Result();}
    }
    private static String filter(javax.swing.filechooser.FileFilter filter) {
        List<String> rules=new ArrayList<String>();
        if(filter instanceof FileNameExtensionFilter)for(String extension:((FileNameExtensionFilter)filter).getExtensions())rules.add("[0,"+quote("*."+extension)+"]");
        else rules.add("[0,\"*\"]");
        return "["+quote(filter.getDescription()==null?"Files":filter.getDescription())+",["+String.join(",",rules)+"]]";
    }
    private static void accessories(Component component,List<Component> controls) {
        if(component instanceof JCheckBox || component instanceof JComboBox)controls.add(component);
        else if(component instanceof java.awt.Container)for(Component child:((java.awt.Container)component).getComponents())accessories(child,controls);
    }
    public static int showSwing(JFileChooser chooser,Component parent,String approveText) {
        boolean save=chooser.getDialogType()==JFileChooser.SAVE_DIALOG;
        Map<String,String> options=new LinkedHashMap<String,String>();
        options.put("multiple",String.valueOf(chooser.isMultiSelectionEnabled()));
        options.put("choose_files",String.valueOf(chooser.getFileSelectionMode()!=JFileChooser.DIRECTORIES_ONLY));
        options.put("choose_directories",String.valueOf(chooser.getFileSelectionMode()!=JFileChooser.FILES_ONLY));
        options.put("directory",String.valueOf(chooser.getFileSelectionMode()==JFileChooser.DIRECTORIES_ONLY));
        if(chooser.getCurrentDirectory()!=null)options.put("current_folder",quote(chooser.getCurrentDirectory().getPath()));
        if(save && chooser.getSelectedFile()!=null)options.put("current_name",quote(chooser.getSelectedFile().getName()));
        if(approveText!=null)options.put("accept_label",quote(approveText));
        List<String> filters=new ArrayList<String>();
        for(javax.swing.filechooser.FileFilter entry:chooser.getChoosableFileFilters())filters.add(filter(entry));
        if(!filters.isEmpty())options.put("filters","["+String.join(",",filters)+"]");
        if(chooser.getFileFilter()!=null)options.put("current_filter",filter(chooser.getFileFilter()));
        List<Component> controls=new ArrayList<Component>();
        if(chooser.getAccessory()!=null)accessories(chooser.getAccessory(),controls);
        List<String> choices=new ArrayList<String>();
        for(int i=0;i<controls.size()&&i<32;i++) {
            Component control=controls.get(i);String label=control.getAccessibleContext()!=null?control.getAccessibleContext().getAccessibleName():null;
            String values="[]",selected="false";
            if(control instanceof JCheckBox){JCheckBox check=(JCheckBox)control;label=check.getText();selected=String.valueOf(check.isSelected());}
            else {
                JComboBox<?> combo=(JComboBox<?>)control;if(combo.getItemCount()==0)continue;List<String> items=new ArrayList<String>();
                for(int j=0;j<combo.getItemCount()&&j<128;j++)items.add("["+quote(String.valueOf(j))+","+quote(String.valueOf(combo.getItemAt(j)))+"]");
                values="["+String.join(",",items)+"]";selected=combo.getSelectedIndex()<0?"":String.valueOf(combo.getSelectedIndex());
            }
            choices.add("["+quote("swing-"+i)+","+quote(label==null?"Option":label)+","+values+","+quote(selected)+"]");
        }
        if(!choices.isEmpty())options.put("choices","["+String.join(",",choices)+"]");
        String title=chooser.getDialogTitle();if(title==null)title=save?"Save":"Open";
        for(;;) {
            Result result=choose(save?"SaveFile":"OpenFile",title,options);
            if(result.response!=0){chooser.cancelSelection();return result.response==1?JFileChooser.CANCEL_OPTION:JFileChooser.ERROR_OPTION;}
            javax.swing.filechooser.FileFilter selectedFilter=chooser.getFileFilter();
            for(javax.swing.filechooser.FileFilter entry:chooser.getChoosableFileFilters())if(Objects.equals(entry.getDescription(),result.filter)){selectedFilter=entry;chooser.setFileFilter(entry);break;}
            boolean accepted=true;
            for(File file:result.files)if(!file.isDirectory() && selectedFilter!=null && !selectedFilter.accept(file))accepted=false;
            if(!accepted)continue;
            for(int i=0;i<controls.size();i++) {
                String value=result.choices.get("swing-"+i);if(value==null)continue;
                Component control=controls.get(i);
                if(control instanceof JCheckBox)((JCheckBox)control).setSelected(value.equals("true"));
                else {try{int index=Integer.parseInt(value);JComboBox<?> combo=(JComboBox<?>)control;if(index>=0&&index<combo.getItemCount())combo.setSelectedIndex(index);}catch(NumberFormatException ignored){}}
            }
            if(chooser.isMultiSelectionEnabled())chooser.setSelectedFiles(result.files.toArray(new File[0]));
            else chooser.setSelectedFile(result.files.get(0));
            chooser.approveSelection();return JFileChooser.APPROVE_OPTION;
        }
    }
    public static void showAwt(FileDialog chooser) {
        Map<String,String> options=new LinkedHashMap<String,String>();
        boolean save=chooser.getMode()==FileDialog.SAVE;
        options.put("multiple",String.valueOf(chooser.isMultipleMode()));
        if(chooser.getDirectory()!=null)options.put("current_folder",quote(chooser.getDirectory()));
        if(save && chooser.getFile()!=null)options.put("current_name",quote(new File(chooser.getFile()).getName()));
        for(;;) {
            Result result=choose(save?"SaveFile":"OpenFile",chooser.getTitle(),options);
            if(result.response!=0){chooser.setFile(null);setAwtFiles(chooser,new File[0]);return;}
            boolean accepted=true;
            if(chooser.getFilenameFilter()!=null)for(File file:result.files)if(!chooser.getFilenameFilter().accept(file.getParentFile(),file.getName()))accepted=false;
            if(!accepted)continue;
            File first=result.files.get(0);chooser.setDirectory(first.getParent());chooser.setFile(first.getName());setAwtFiles(chooser,result.files.toArray(new File[0]));return;
        }
    }
    private static void setAwtFiles(FileDialog dialog,File[] files) {
        try {Method setter=FileDialog.class.getDeclaredMethod("setFiles",File[].class);setter.setAccessible(true);setter.invoke(dialog,(Object)files);}
        catch(ReflectiveOperationException unavailable){throw new IllegalStateException("AWT selected-files API unavailable",unavailable);}
    }
    public static Object wrapIntelliJ(Object target,Object descriptor,String interfaceName) {
        return IntelliJChooser.wrap(target,descriptor,interfaceName);
    }
}
