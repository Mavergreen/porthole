package dev.mavergreen.porthole;

import java.lang.instrument.ClassFileTransformer;
import java.security.ProtectionDomain;
import org.objectweb.asm.*;

/** Match stable API shapes; no application versions or vendor byte offsets. */
public final class ChooserTransformer implements ClassFileTransformer {
    private static final String BRIDGE="dev/mavergreen/porthole/ChooserBridge";
    public byte[] transform(ClassLoader loader,String name,Class<?> redefining,ProtectionDomain domain,byte[] original) {
        boolean swing="javax/swing/JFileChooser".equals(name),awt="java/awt/Dialog".equals(name);
        boolean idea=name!=null && name.startsWith("com/intellij/openapi/fileChooser/");
        if(!swing && !awt && !idea)return null;
        try {
            ClassReader reader=new ClassReader(original);
            ClassWriter writer=new ClassWriter(reader,ClassWriter.COMPUTE_MAXS);
            final boolean[] changed={false};
            reader.accept(new ClassVisitor(Opcodes.ASM9,writer) {
                public MethodVisitor visitMethod(int access,String method,String desc,String signature,String[] exceptions) {
                    MethodVisitor output=super.visitMethod(access,method,desc,signature,exceptions);
                    if((access&(Opcodes.ACC_ABSTRACT|Opcodes.ACC_NATIVE))!=0)return output;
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
