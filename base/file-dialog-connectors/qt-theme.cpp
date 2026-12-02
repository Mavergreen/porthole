/* Prepare the public portal theme during QGuiApplication construction, before application callbacks.
 * This helper uses QtCore/DBus only: no QtWidgets module is loaded into QML apps. */
#include <QCoreApplication>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusReply>
#include <QEvent>
#include <QEventLoop>
extern "C" void porthole_qml_prepare_choosers() {
    static thread_local bool preparing=false;
    if(preparing||!QCoreApplication::instance())return;
    preparing=true;
    QDBusMessage query=QDBusMessage::createMethodCall(QStringLiteral("org.freedesktop.portal.Desktop"),QStringLiteral("/org/freedesktop/portal/desktop"),QStringLiteral("org.freedesktop.DBus.Properties"),QStringLiteral("Get"));
    query<<QStringLiteral("org.freedesktop.portal.FileChooser")<<QStringLiteral("version");
    QDBusReply<QVariant> version=QDBusConnection::sessionBus().call(query,QDBus::Block,2000);
    if(version.isValid()&&version.value().toUInt()>=4){QCoreApplication::sendPostedEvents(nullptr,QEvent::MetaCall);QCoreApplication::processEvents(QEventLoop::ExcludeUserInputEvents);}
    preparing=false;
}
