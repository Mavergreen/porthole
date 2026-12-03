import com.intellij.openapi.ui.Messages;
import javax.swing.ImageIcon;

public final class IdeaUI {
    public static void main(String[] args) {
        String[] options = {"Red", "Green"};
        if (Messages.showDialog(null, "IDE choice", "IDE", options, 1, null) != 1) {
            throw new AssertionError("native IDE option result");
        }
        if (Messages.showDialog(null, "Custom icon", "IDE", options, 1, new ImageIcon()) != 37) {
            throw new AssertionError("custom icon did not use stock IDE implementation");
        }
    }
}
