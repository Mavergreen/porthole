import org.eclipse.swt.SWT;
import org.eclipse.swt.widgets.Display;
import org.eclipse.swt.widgets.MessageBox;
import org.eclipse.swt.widgets.Shell;

public final class SwtUI {
    public static void main(String[] args) {
        Display display = new Display();
        try {
            Shell owner = new Shell(display);
            owner.setText("SWT owner");
            owner.setSize(200, 100);
            owner.open();
            while (display.readAndDispatch()) { }
            String mode = args.length == 0 ? "accept" : args[0];
            MessageBox box = new MessageBox(owner, SWT.ICON_QUESTION | SWT.OK | SWT.CANCEL | SWT.PRIMARY_MODAL);
            box.setText("SWT question");
            box.setMessage("Ordinary SWT MessageBox");
            int actual = box.open();
            // SWT 4.29 GTK3 passes through GTK_RESPONSE_DELETE_EVENT for a window close.
            int expected = mode.equals("close") ? -4 : mode.equals("cancel") ? SWT.CANCEL : SWT.OK;
            if (actual != expected) throw new AssertionError("Unexpected SWT response " + actual);
        } finally {
            display.dispose();
        }
    }
}
