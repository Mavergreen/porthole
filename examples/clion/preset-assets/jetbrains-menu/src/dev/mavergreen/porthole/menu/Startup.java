package dev.mavergreen.porthole.menu;

import com.intellij.ide.AppLifecycleListener;
import com.intellij.openapi.application.ApplicationManager;
import com.intellij.openapi.project.Project;
import com.intellij.openapi.startup.StartupActivity;

import java.util.List;

public final class Startup implements StartupActivity.DumbAware, AppLifecycleListener {
    @Override public void appFrameCreated(List<String> commandLineArgs) {
        start();
    }

    @Override public void welcomeScreenDisplayed() {
        start();
    }

    @Override public void runActivity(Project project) {
        start();
    }

    private static void start() {
        if (System.getenv("PORTHOLE_JETBRAINS_MENU_SOCKET") != null) {
            ApplicationManager.getApplication().getService(MenuService.class);
        }
    }
}
