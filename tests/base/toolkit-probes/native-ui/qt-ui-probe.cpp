#include <QApplication>
#include <QEventLoop>
#include <QInputDialog>
#include <QLineEdit>
#include <QMessageBox>
#include <QPointer>
#include <QPushButton>
#include <QTimer>

int main(int argc, char **argv)
{
    QApplication app(argc, argv);
    if (argc != 2)
        return 2;
    const QString scenario = QString::fromLocal8Bit(argv[1]);
    if (scenario == "window" || scenario == "owner-loss") {
        QPointer<QWidget> owner(new QWidget);
        owner->show();
        qputenv("PORTHOLE_QT_UI_OWNER", QByteArray("x11:") + QByteArray::number(static_cast<qulonglong>(owner->winId()), 16));
        QMessageBox *box = new QMessageBox(QMessageBox::NoIcon, "Choose action", "Choose one action.",
                                          QMessageBox::Ok | QMessageBox::Cancel, owner);
        box->setWindowModality(Qt::WindowModal);
        box->setDefaultButton(QMessageBox::Ok);
        box->setEscapeButton(QMessageBox::Cancel);
        if (scenario == "owner-loss")
            QTimer::singleShot(750, owner, SLOT(deleteLater()));
        QTimer::singleShot(2500, box, SLOT(reject()));
        const int result = static_cast<QDialog *>(box)->exec();
        delete owner.data();
        return result == (scenario == "window" ? int(QMessageBox::Ok) : int(QDialog::Rejected)) ? 0 : 3;
    }
    if (scenario == "open-stock") {
        QMessageBox box(QMessageBox::NoIcon, "Choose action", "Choose one action.", QMessageBox::Ok);
        QEventLoop finished;
        QObject::connect(&box, SIGNAL(finished(int)), &finished, SLOT(quit()));
        QTimer::singleShot(250, box.button(QMessageBox::Ok), SLOT(click()));
        QTimer::singleShot(2500, &finished, SLOT(quit()));
        static_cast<QDialog &>(box).open();
        if (!box.isVisible())
            return 3;
        finished.exec();
        return box.standardButton(box.clickedButton()) == QMessageBox::Ok ? 0 : 3;
    }
    if (scenario == "custom") {
        QMessageBox box(QMessageBox::NoIcon, "Choose action", "Choose one action.",
                        QMessageBox::Ok | QMessageBox::Cancel);
        QPushButton *button = box.addButton("Custom", QMessageBox::ActionRole);
        QTimer::singleShot(250, button, SLOT(click()));
        static_cast<QDialog &>(box).exec();
        return box.clickedButton() == button ? 0 : 3;
    }
    if (scenario == "alert" || scenario == "cancel" || scenario == "unavailable" || scenario == "uncertain") {
        QMessageBox box(QMessageBox::NoIcon, "Choose action", "Choose one action.",
                        QMessageBox::Ok | QMessageBox::Cancel);
        box.setDefaultButton(QMessageBox::Ok);
        box.setEscapeButton(QMessageBox::Cancel);
        if (scenario == "unavailable") {
            QTimer::singleShot(2500, &box, SLOT(accept()));
            return static_cast<QDialog &>(box).exec() == QDialog::Accepted ? 0 : 3;
        }
        // The stock dialog remains open without a click. Time out so an absent
        // bridge produces a test failure rather than hanging the probe.
        QTimer::singleShot(2500, &box, SLOT(reject()));
        const QMessageBox::StandardButton expected = scenario == "alert" ? QMessageBox::Ok : QMessageBox::Cancel;
        const int result = static_cast<QDialog &>(box).exec();
        return result == expected && box.standardButton(box.clickedButton()) == expected ? 0 : 3;
    }
    if (scenario == "static-alert") {
        QTimer::singleShot(2500, &app, SLOT(quit()));
        return QMessageBox::question(0, "Choose action", "Choose one action.",
                                     QMessageBox::Ok | QMessageBox::Cancel) == QMessageBox::Ok ? 0 : 3;
    }
    if (scenario == "static-choice" || scenario == "static-text" || scenario == "static-integer") {
        QTimer::singleShot(2500, &app, SLOT(quit()));
        bool ok = false;
        if (scenario == "static-choice") {
            const QString selected = QInputDialog::getItem(0, "Input", "Choose a minute",
                QStringList() << "5 minutes" << "10 minutes", 0, false, &ok);
            return ok && selected == "10 minutes" ? 0 : 4;
        }
        if (scenario == "static-text") {
            const QString value = QInputDialog::getText(0, "Input", "Choose a minute",
                QLineEdit::Normal, "initial", &ok);
            return ok && value == "changed" ? 0 : 4;
        }
        const int value = QInputDialog::getInt(0, "Input", "Choose a minute", -1, -10, 10, 1, &ok);
        return ok && value == 7 ? 0 : 4;
    }
    QInputDialog input;
    input.setWindowTitle("Input");
    input.setLabelText("Choose a minute");
    QTimer::singleShot(2500, &input, SLOT(reject()));
    if (scenario == "choice") {
        input.setComboBoxItems(QStringList() << "5 minutes" << "10 minutes");
        return static_cast<QDialog &>(input).exec() == QDialog::Accepted && input.textValue() == "10 minutes" ? 0 : 4;
    }
    if (scenario == "text") {
        input.setTextValue("initial");
        return static_cast<QDialog &>(input).exec() == QDialog::Accepted && input.textValue() == "changed" ? 0 : 4;
    }
    if (scenario == "integer") {
        input.setInputMode(QInputDialog::IntInput);
        input.setIntRange(-10, 10);
        input.setIntValue(-1);
        return static_cast<QDialog &>(input).exec() == QDialog::Accepted && input.intValue() == 7 ? 0 : 4;
    }
    return 2;
}
