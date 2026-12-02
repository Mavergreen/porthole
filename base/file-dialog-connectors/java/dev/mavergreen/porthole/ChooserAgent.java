package dev.mavergreen.porthole;

import java.io.File;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.Method;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.Set;
import java.util.jar.JarFile;

public final class ChooserAgent {
    public static void premain(String options,Instrumentation instrumentation) throws Exception {
        File jar=new File(ChooserAgent.class.getProtectionDomain().getCodeSource().getLocation().toURI());
        instrumentation.appendToBootstrapClassLoaderSearch(new JarFile(jar));
        boolean retransform=instrumentation.isRetransformClassesSupported();
        instrumentation.addTransformer(new ChooserTransformer(),retransform);
        // Java8 has no modules. Later JDKs need java.desktop to read the
        // bootstrap helper, and AWT's native selected-files setter opened.
        try {
            Class<?> module=Class.forName("java.lang.Module");
            Method getModule=Class.class.getMethod("getModule");
            Object desktop=getModule.invoke(Class.forName("java.awt.Dialog",false,null));
            Object bridge=getModule.invoke(Class.forName("dev.mavergreen.porthole.ChooserBridge",false,null));
            Map<String,Set<Object>> opens=new HashMap<String,Set<Object>>();
            opens.put("java.awt",Collections.singleton(bridge));
            Instrumentation.class.getMethod("redefineModule",module,Set.class,Map.class,Map.class,Set.class,Map.class)
                .invoke(instrumentation,desktop,Collections.singleton(bridge),Collections.emptyMap(),opens,Collections.emptySet(),Collections.emptyMap());
        } catch(ClassNotFoundException java8OrHeadless) {
            // A headless-only runtime has no file chooser to integrate.
        }
        if(retransform)for(Class<?> type:instrumentation.getAllLoadedClasses()) {
            String name=type.getName();
            if((name.equals("javax.swing.JFileChooser")||name.equals("java.awt.Dialog")) && instrumentation.isModifiableClass(type))instrumentation.retransformClasses(type);
        }
    }
}
