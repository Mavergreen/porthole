#include <QApplication>
#include <QColorDialog>
#include <QTimer>

int main(int argc, char **argv)
{
    QApplication app(argc, argv);
    if (argc != 2)
        return 2;
    const QString scenario = QString::fromLocal8Bit(argv[1]);
    const bool opaque = scenario == "opaque";
    const QColor initial = QColor::fromRgba64(0x1122, 0x2345, 0x3456, opaque ? 0xffff : 0x7788);
    auto options = opaque ? QColorDialog::ColorDialogOptions() : QColorDialog::ShowAlphaChannel;
    if (scenario == "custom")
        options |= QColorDialog::DontUseNativeDialog;
    bool stockSeen = false;
    QTimer::singleShot(1000, [&] {
        if (auto *dialog = qobject_cast<QColorDialog *>(QApplication::activeModalWidget())) {
            stockSeen = true;
            dialog->reject();
        }
    });
    const QColor chosen = QColorDialog::getColor(initial, nullptr, QStringLiteral("Choose a color"), options);
    if (scenario == "custom" || scenario == "disabled" || scenario == "unavailable")
        return stockSeen && !chosen.isValid() ? 0 : 3;
    if (scenario == "cancel" || scenario == "malformed")
        return !stockSeen && !chosen.isValid() ? 0 : 3;
    const QRgba64 expected = QRgba64::fromRgba64(0x1234, 0x4567, 0x89ab, opaque ? 0xffff : 0xcdef);
    return chosen.isValid() && chosen.rgba64() == expected ? 0 : 3;
}
