import dev.mavergreen.porthole.ChooserTransformer;
import java.io.ByteArrayOutputStream;
import java.io.InputStream;
import org.objectweb.asm.*;

public class JavaAgentContract {
  static byte[] bytes(String resource) throws Exception {
    try(InputStream in=ClassLoader.getSystemResourceAsStream(resource)) {
      ByteArrayOutputStream out=new ByteArrayOutputStream();byte[] buffer=new byte[8192];int n;
      while((n=in.read(buffer))!=-1)out.write(buffer,0,n);return out.toByteArray();
    }
  }
  public static void main(String[] args) throws Exception {
    ChooserTransformer transformer=new ChooserTransformer();
    for(String name:new String[]{"javax/swing/JFileChooser","java/awt/Dialog"}) {
      byte[] result=transformer.transform(null,name,null,null,bytes(name+".class"));
      if(result==null)throw new AssertionError("missing transform "+name);
      final boolean[] bridge={false};
      new ClassReader(result).accept(new ClassVisitor(Opcodes.ASM9) {
        public MethodVisitor visitMethod(int access,String name,String descriptor,String signature,String[] exceptions) {
          return new MethodVisitor(Opcodes.ASM9) {
            public void visitMethodInsn(int opcode,String owner,String name,String desc,boolean iface) {
              if(owner.equals("dev/mavergreen/porthole/ChooserBridge"))bridge[0]=true;
            }
          };
        }
      },0);
      if(!bridge[0])throw new AssertionError("no native bridge call");
    }
    if(transformer.transform(null,"unrelated/Class",null,null,new byte[]{1,2})!=null)throw new AssertionError("unrelated class modified");
    System.out.println("PASS actual JDK chooser bytecode contract");
  }
}
