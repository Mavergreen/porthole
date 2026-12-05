package dev.mavergreen.porthole;

import java.io.File;
import java.lang.instrument.Instrumentation;
import java.lang.reflect.Method;
import java.security.CodeSource;
import java.util.Collections;
import java.util.HashMap;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.jar.JarFile;

public final class ChooserAgent {
    private static void openJavaFx(Instrumentation instrumentation, Method redefine, Object bridge) throws Exception {
        Class<?> layer=Class.forName("java.lang.ModuleLayer");
        Object boot=layer.getMethod("boot").invoke(null);
        Method find=layer.getMethod("findModule",String.class);
        Optional<?> controls=(Optional<?>)find.invoke(boot,"javafx.controls");
        Optional<?> graphics=(Optional<?>)find.invoke(boot,"javafx.graphics");
        if(!controls.isPresent() || !graphics.isPresent()) return;
        for(Object fx:new Object[]{controls.get(),graphics.get()}) {
            String name=fx==controls.get()?"javafx.scene.control":"com.sun.javafx.tk";
            Map<String,Set<Object>> opens=Collections.singletonMap(name,Collections.singleton(bridge));
            redefine.invoke(instrumentation,fx,Collections.singleton(bridge),Collections.emptyMap(),opens,Collections.emptySet(),Collections.emptyMap());
        }
    }

    public static void premain(String options, Instrumentation instrumentation) {
        try {
            File jar;
            if (options != null && !options.isEmpty()) {
                jar = new File(options);
            } else {
                CodeSource source = ChooserAgent.class.getProtectionDomain().getCodeSource();
                if (source == null || source.getLocation() == null) {
                    jar = new File("/usr/local/lib/porthole-java-choosers.jar");
                } else {
                    jar = new File(source.getLocation().toURI());
                }
            }
            install(jar, instrumentation);
        } catch (Exception | LinkageError unavailable) {
            System.err.println("Porthole Java dialog integration unavailable: " + unavailable);
        }
    }

    private static void install(File jar, Instrumentation instrumentation) throws Exception {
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
            Set<?> packages=(Set<?>)module.getMethod("getPackages").invoke(desktop);
            for(String name:new String[]{"sun.awt","sun.awt.X11"}) {
                if(packages.contains(name)) opens.put(name,Collections.singleton(bridge));
            }
            Method redefine=Instrumentation.class.getMethod("redefineModule",module,Set.class,Map.class,Map.class,Set.class,Map.class);
            redefine.invoke(instrumentation,desktop,Collections.singleton(bridge),Collections.emptyMap(),opens,Collections.emptySet(),Collections.emptyMap());
            try { openJavaFx(instrumentation,redefine,bridge); } catch (Exception unsupportedJavaFx) { }
        } catch(ClassNotFoundException java8OrHeadless) {
            // A headless-only runtime has no file chooser to integrate.
        }
        if(retransform)for(Class<?> type:instrumentation.getAllLoadedClasses()) {
            String name=type.getName();
            if((name.equals("javax.swing.JFileChooser")||name.equals("javax.swing.JOptionPane")||name.equals("java.awt.Dialog")) && instrumentation.isModifiableClass(type))instrumentation.retransformClasses(type);
        }
    }
}
