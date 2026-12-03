#include <KGuiItem>
#include <KMessageBox>
#include <QApplication>
#include <QCheckBox>
#include <QDialog>
#include <QDialogButtonBox>
#include <QPushButton>
#include <QTimer>

int main(int argc, char **argv)
{
    QApplication app(argc, argv);
    const bool custom = argc == 2 && QString::fromLocal8Bit(argv[1]) == "custom";
    bool dialogSeen = false;
    QTimer::singleShot(500, [&] {
        QDialog *dialog = qobject_cast<QDialog *>(QApplication::activeModalWidget());
        QDialogButtonBox *buttons = dialog ? dialog->findChild<QDialogButtonBox *>() : nullptr;
        if (!buttons)
            return;
        bool hasDefault = false;
        QPushButton *stop = nullptr;
        for (QAbstractButton *button : buttons->buttons()) {
            QPushButton *push = qobject_cast<QPushButton *>(button);
            if (push && push->text() == "Proceed")
                hasDefault = push->isDefault();
            if (push && push->text() == "Stop")
                stop = push;
        }
        dialogSeen = hasDefault && stop && (dialog->findChild<QCheckBox *>() != nullptr) == custom;
        if (stop)
            stop->click();
        else
            dialog->reject();
    });
    QTimer::singleShot(3500, &app, SLOT(quit()));
    const KMessageBox::ButtonCode result = KMessageBox::warningContinueCancel(
        nullptr, "Stock KDE message", "Native UI probe", KGuiItem("Proceed"), KGuiItem("Stop"),
        custom ? QStringLiteral("porthole-probe-only") : QString(), KMessageBox::Options());
    return dialogSeen && result == KMessageBox::Cancel ? 0 : 3;
}
