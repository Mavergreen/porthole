import java.awt.Dialog;
import java.awt.EventQueue;
import java.awt.GraphicsEnvironment;
import java.awt.HeadlessException;
import javax.swing.*;

public final class SwingUI {
    private static final class Choice {
        @Override public String toString() { return "Same"; }
    }

    public static void main(String[] args) throws Exception {
        EventQueue.invokeAndWait(() -> {
            JFrame owner = GraphicsEnvironment.isHeadless() ? null : new JFrame("Dialog owner");
            boolean[] events = {false};
            if (owner != null) {
                owner.setSize(200, 100);
                owner.setVisible(true);
            }
            Timer event = new Timer(5, e -> events[0] = true);
            event.setRepeats(false);
            event.start();
            if (JOptionPane.showConfirmDialog(owner, "Choose a result", "Confirm",
                                             JOptionPane.YES_NO_CANCEL_OPTION) != JOptionPane.NO_OPTION) {
                throw new AssertionError("wrong option result");
            }
            if (!events[0]) throw new AssertionError("Swing event loop stalled");
            if (owner != null) {
                Dialog custom = new Dialog(owner, "Stock AWT dialog", true);
                custom.setSize(100, 100);
                boolean[] ran = {false};
                Timer close = new Timer(10, e -> {
                    ran[0] = custom.isShowing();
                    custom.dispose();
                });
                close.setRepeats(false);
                close.start();
                custom.setVisible(true);
                if (!ran[0]) throw new AssertionError("custom AWT dialog did not reach stock UI");
                owner.dispose();
            }
            Choice one = new Choice();
            Choice two = new Choice();
            Object picked = JOptionPane.showInputDialog(null, "Choose an object", "Select",
                JOptionPane.QUESTION_MESSAGE, null, new Object[] {one, two}, one);
            if (picked != two) throw new AssertionError("object identity lost");
            if (!"Résumé".equals(JOptionPane.showInputDialog(null, "Type text", "Edit",
                    JOptionPane.PLAIN_MESSAGE, null, null, "Initial"))) {
                throw new AssertionError("wrong text result");
            }
            if (JOptionPane.showInputDialog(null, "Close me") != null) {
                throw new AssertionError("close changed input result");
            }
            if (GraphicsEnvironment.isHeadless()) {
                try {
                    JOptionPane.showMessageDialog(null, new JLabel("Custom"));
                    throw new AssertionError("custom component did not reach stock Swing");
                } catch (HeadlessException expected) {
                    // This stock-only fixture has no display on purpose.
                }
            }
        });
    }
}
