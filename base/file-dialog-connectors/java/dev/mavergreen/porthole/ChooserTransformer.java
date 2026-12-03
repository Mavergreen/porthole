package dev.mavergreen.porthole;

import java.lang.instrument.ClassFileTransformer;
import java.security.ProtectionDomain;
import org.objectweb.asm.*;

/** Match stable API shapes; no application versions or vendor byte offsets. */
public final class ChooserTransformer implements ClassFileTransformer {
    private static final String BRIDGE="dev/mavergreen/porthole/ChooserBridge";
    private static final String SWING_UI="dev/mavergreen/porthole/SwingUi";
    private static final String SWING_OPTION="(Ljava/awt/Component;Ljava/lang/Object;Ljava/lang/String;IILjavax/swing/Icon;[Ljava/lang/Object;Ljava/lang/Object;)";
    private static final String SWING_INPUT="(Ljava/awt/Component;Ljava/lang/Object;Ljava/lang/String;ILjavax/swing/Icon;[Ljava/lang/Object;Ljava/lang/Object;)";

    private static final String IDEA_MESSAGE="(Ljava/awt/Component;Ljava/lang/String;Ljava/lang/String;[Ljava/lang/String;ILjavax/swing/Icon;)";

    private static MethodVisitor intellijMessage(MethodVisitor output) {
        return new MethodVisitor(Opcodes.ASM9,output) {
            @Override public void visitCode() {
                super.visitCode();
                Label stock=new Label();
                for(int index=0;index<6;index++) {
                    mv.visitVarInsn(index==4?Opcodes.ILOAD:Opcodes.ALOAD,index);
                }
                mv.visitMethodInsn(Opcodes.INVOKESTATIC,SWING_UI,"intellij",IDEA_MESSAGE+"Ljava/lang/Integer;",false);
                mv.visitInsn(Opcodes.DUP);
                mv.visitJumpInsn(Opcodes.IFNULL,stock);
                mv.visitMethodInsn(Opcodes.INVOKEVIRTUAL,"java/lang/Integer","intValue","()I",false);
                mv.visitInsn(Opcodes.IRETURN);
                mv.visitLabel(stock);
                mv.visitFrame(Opcodes.F_SAME1,0,null,1,new Object[]{"java/lang/Integer"});
                mv.visitInsn(Opcodes.POP);
            }
        };
    }

    private static MethodVisitor swingUi(MethodVisitor output, boolean option) {
        return new MethodVisitor(Opcodes.ASM9,output) {
            @Override public void visitCode() {
                super.visitCode();
                Label stock=new Label();
                int arguments=option?8:7;
                for(int index=0;index<arguments;index++) {
                    boolean integer=index==3 || (option && index==4);
                    mv.visitVarInsn(integer?Opcodes.ILOAD:Opcodes.ALOAD,index);
                }
                String type=option?"java/lang/Integer":"[Ljava/lang/Object;";
                mv.visitMethodInsn(Opcodes.INVOKESTATIC,SWING_UI,option?"option":"input",
                    option?SWING_OPTION+"Ljava/lang/Integer;":SWING_INPUT+"[Ljava/lang/Object;",false);
                mv.visitInsn(Opcodes.DUP);
                mv.visitJumpInsn(Opcodes.IFNULL,stock);
                if(option) {
                    mv.visitMethodInsn(Opcodes.INVOKEVIRTUAL,"java/lang/Integer","intValue","()I",false);
                    mv.visitInsn(Opcodes.IRETURN);
                } else {
                    mv.visitInsn(Opcodes.ICONST_0);
                    mv.visitInsn(Opcodes.AALOAD);
                    mv.visitInsn(Opcodes.ARETURN);
                }
                mv.visitLabel(stock);
                mv.visitFrame(Opcodes.F_SAME1,0,null,1,new Object[]{type});
                mv.visitInsn(Opcodes.POP);
            }
        };
    }

    public byte[] transform(ClassLoader loader,String name,Class<?> redefining,ProtectionDomain domain,byte[] original) {
        boolean swing="javax/swing/JFileChooser".equals(name),awt="java/awt/Dialog".equals(name);
        boolean swingUi="javax/swing/JOptionPane".equals(name);
        boolean idea=name!=null && name.startsWith("com/intellij/openapi/fileChooser/");
        boolean ideaMessage="com/intellij/openapi/ui/Messages".equals(name);
        boolean javafx="javafx/scene/control/Dialog".equals(name) && loader==ClassLoader.getSystemClassLoader();
        if(!swing && !awt && !idea && !swingUi && !ideaMessage && !javafx)return null;
        try {
            ClassReader reader=new ClassReader(original);
            ClassWriter writer=new ClassWriter(reader,ClassWriter.COMPUTE_MAXS);
            final boolean[] changed={false};
            reader.accept(new ClassVisitor(Opcodes.ASM9,writer) {
                public MethodVisitor visitMethod(int access,String method,String desc,String signature,String[] exceptions) {
                    MethodVisitor output=super.visitMethod(access,method,desc,signature,exceptions);
                    if((access&(Opcodes.ACC_ABSTRACT|Opcodes.ACC_NATIVE))!=0)return output;
                    if(javafx && method.equals("showAndWait") && desc.equals("()Ljava/util/Optional;")) {
                        changed[0]=true;
                        return new MethodVisitor(Opcodes.ASM9,output) {
                            @Override public void visitCode() {
                                super.visitCode();
                                Label stock=new Label();
                                mv.visitVarInsn(Opcodes.ALOAD,0);
                                mv.visitMethodInsn(Opcodes.INVOKESTATIC,"dev/mavergreen/porthole/JavaFxUi","present",
                                    "(Ljava/lang/Object;)Ljava/util/Optional;",false);
                                mv.visitInsn(Opcodes.DUP);
                                mv.visitJumpInsn(Opcodes.IFNULL,stock);
                                mv.visitInsn(Opcodes.ARETURN);
                                mv.visitLabel(stock);
                                mv.visitFrame(Opcodes.F_SAME1,0,null,1,new Object[]{"java/util/Optional"});
                                mv.visitInsn(Opcodes.POP);
                            }
                        };
                    }
                    if(ideaMessage && (access&Opcodes.ACC_STATIC)!=0 && method.equals("showDialog") &&
                            desc.equals(IDEA_MESSAGE+"I")) {
                        changed[0]=true;
                        return intellijMessage(output);
                    }
                    if(swingUi && (access&Opcodes.ACC_STATIC)!=0) {
                        if(method.equals("showOptionDialog") && desc.equals(SWING_OPTION+"I")) {
                            changed[0]=true;
                            return swingUi(output,true);
                        }
                        if(method.equals("showInputDialog") && desc.equals(SWING_INPUT+"Ljava/lang/Object;")) {
                            changed[0]=true;
                            return swingUi(output,false);
                        }
                    }
                    if(swing && method.equals("showDialog") && desc.equals("(Ljava/awt/Component;Ljava/lang/String;)I")) {
                        changed[0]=true;output.visitCode();output.visitVarInsn(Opcodes.ALOAD,0);output.visitVarInsn(Opcodes.ALOAD,1);output.visitVarInsn(Opcodes.ALOAD,2);
                        output.visitMethodInsn(Opcodes.INVOKESTATIC,BRIDGE,"showSwing","(Ljavax/swing/JFileChooser;Ljava/awt/Component;Ljava/lang/String;)I",false);
                        output.visitInsn(Opcodes.IRETURN);output.visitMaxs(0,0);output.visitEnd();return null;
                    }
                    if(awt && method.equals("show") && desc.equals("()V")) {
                        changed[0]=true;
                        return new MethodVisitor(Opcodes.ASM9,output) {
                            public void visitCode() {
                                super.visitCode();Label normal=new Label();
                                mv.visitVarInsn(Opcodes.ALOAD,0);mv.visitTypeInsn(Opcodes.INSTANCEOF,"java/awt/FileDialog");mv.visitJumpInsn(Opcodes.IFEQ,normal);
                                mv.visitVarInsn(Opcodes.ALOAD,0);mv.visitTypeInsn(Opcodes.CHECKCAST,"java/awt/FileDialog");
                                mv.visitMethodInsn(Opcodes.INVOKESTATIC,BRIDGE,"showAwt","(Ljava/awt/FileDialog;)V",false);mv.visitInsn(Opcodes.RETURN);
                                mv.visitLabel(normal);mv.visitFrame(Opcodes.F_SAME,0,null,0,null);
                            }
                        };
                    }
                    Type result=Type.getReturnType(desc);String type=result.getSort()==Type.OBJECT?result.getInternalName():"";
                    if(idea && (type.equals("com/intellij/openapi/fileChooser/FileChooserDialog") || type.equals("com/intellij/openapi/fileChooser/PathChooserDialog") || type.equals("com/intellij/openapi/fileChooser/FileSaverDialog"))) {
                        int index=(access&Opcodes.ACC_STATIC)==0?1:0,descriptorIndex=-1;
                        for(Type argument:Type.getArgumentTypes(desc)) {
                            if(argument.getSort()==Type.OBJECT && (argument.getInternalName().equals("com/intellij/openapi/fileChooser/FileChooserDescriptor") || argument.getInternalName().equals("com/intellij/openapi/fileChooser/FileSaverDescriptor")))descriptorIndex=index;
                            index+=argument.getSize();
                        }
                        if(descriptorIndex>=0) {
                            changed[0]=true;final int descriptorLocal=descriptorIndex;
                            return new MethodVisitor(Opcodes.ASM9,output) {
                                public void visitInsn(int opcode) {
                                    if(opcode==Opcodes.ARETURN) {
                                        mv.visitVarInsn(Opcodes.ALOAD,descriptorLocal);mv.visitLdcInsn(type.replace('/','.'));
                                        mv.visitMethodInsn(Opcodes.INVOKESTATIC,BRIDGE,"wrapIntelliJ","(Ljava/lang/Object;Ljava/lang/Object;Ljava/lang/String;)Ljava/lang/Object;",false);
                                        mv.visitTypeInsn(Opcodes.CHECKCAST,type);
                                    }
                                    super.visitInsn(opcode);
                                }
                            };
                        }
                    }
                    return output;
                }
            },0);
            return changed[0]?writer.toByteArray():null;
        } catch(RuntimeException unsupported) {
            System.err.println("Porthole Java chooser: unsupported API shape");return null;
        }
    }
}
