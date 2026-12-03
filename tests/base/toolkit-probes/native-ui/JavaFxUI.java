import java.util.Arrays;
import javafx.application.Platform;
import javafx.scene.control.Alert;
import javafx.scene.control.ButtonType;
import javafx.scene.control.ChoiceDialog;
import javafx.scene.control.Label;
import javafx.scene.control.TextInputDialog;

public final class JavaFxUI {
    private static final class Choice {
        @Override public String toString() { return "Same"; }
    }

    private static void probe() {
        Platform.setImplicitExit(false);
        Alert alert = new Alert(Alert.AlertType.CONFIRMATION);
        alert.setContentText("FX confirm");
        if (!alert.showAndWait().filter(result -> result == ButtonType.OK).isPresent()) {
            throw new AssertionError("FX alert result");
        }
        Choice one = new Choice();
        Choice two = new Choice();
        ChoiceDialog<Choice> choices = new ChoiceDialog<>(one, Arrays.asList(one, two));
        choices.setContentText("FX choice");
        if (!choices.showAndWait().filter(result -> result == two).isPresent()) {
            throw new AssertionError("FX choice identity");
        }
        TextInputDialog input = new TextInputDialog("Initial");
        input.setContentText("FX type");
        if (!input.showAndWait().filter("Résumé"::equals).isPresent()) {
            throw new AssertionError("FX text input result");
        }
        TextInputDialog cancelled = new TextInputDialog();
        cancelled.setContentText("FX cancel");
        if (cancelled.showAndWait().isPresent()) throw new AssertionError("FX cancelled input returned a value");

        Alert custom = new Alert(Alert.AlertType.CONFIRMATION);
        custom.getDialogPane().setContent(new Label("Custom content"));
        boolean[] shown = {false};
        custom.setOnShown(event -> {
            shown[0] = true;
            Platform.runLater(custom::close);
        });
        custom.showAndWait();
        if (!shown[0]) throw new AssertionError("FX lifecycle skipped for custom content");

        Alert interceptedClose = new Alert(Alert.AlertType.CONFIRMATION);
        interceptedClose.setContentText("Keep JavaFX close handler");
        boolean[] closed = {false};
        interceptedClose.setOnCloseRequest(event -> closed[0] = interceptedClose.isShowing());
        Platform.runLater(interceptedClose::close);
        interceptedClose.showAndWait();
        if (!closed[0]) throw new AssertionError("FX stock close handler skipped");
    }

    public static void main(String[] args) {
        Platform.startup(() -> Platform.runLater(() -> {
            try {
                probe();
                Platform.exit();
            } catch (Throwable error) {
                error.printStackTrace();
                System.exit(1);
            }
        }));
    }
}
