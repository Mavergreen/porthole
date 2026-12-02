/* Public Qt APIs only. Built once for each supported Qt major and loaded only
 * into processes already using that major. No application-specific classes. */
#include <QCoreApplication>
#include <QFileDialog>
#include <QWidget>
#include <QtGlobal>
#include <QDBusConnection>
#include <QDBusMessage>
#include <QDBusReply>
#include <QEvent>
#include <QEventLoop>

extern "C" void porthole_qt_initialize_chooser() {
    static bool ready=false;
    static thread_local bool initializing=false;
    if(ready || initializing || !QCoreApplication::instance())return;
    initializing=true;
    QDBusMessage call=QDBusMessage::createMethodCall(QStringLiteral("org.freedesktop.portal.Desktop"),QStringLiteral("/org/freedesktop/portal/desktop"),QStringLiteral("org.freedesktop.DBus.Properties"),QStringLiteral("Get"));
    call << QStringLiteral("org.freedesktop.portal.FileChooser") << QStringLiteral("version");
    QDBusReply<QVariant> response=QDBusConnection::sessionBus().call(call,QDBus::Block,2000);
    if(response.isValid() && response.value().toUInt()>=4) {
        // Qt6's portal theme queries this asynchronously. Dispatch its already
        // queued completion before constructing the first picker helper.
        QCoreApplication::sendPostedEvents(nullptr,QEvent::MetaCall);
        QCoreApplication::processEvents(QEventLoop::ExcludeUserInputEvents);
        ready=true;
    }
    initializing=false;
}

class NativeFilePolicy {
    bool restore;
public:
    explicit NativeFilePolicy(QObject *object):restore(false) {
        porthole_qt_initialize_chooser();
        QFileDialog *dialog=qobject_cast<QFileDialog *>(object);
        if(!dialog)return;
        restore=QCoreApplication::testAttribute(Qt::AA_DontUseNativeDialogs);
        if(restore)QCoreApplication::setAttribute(Qt::AA_DontUseNativeDialogs,false);
        dialog->setOption(QFileDialog::DontUseNativeDialog,false);
    }
    ~NativeFilePolicy(){if(restore)QCoreApplication::setAttribute(Qt::AA_DontUseNativeDialogs,true);}
};
extern "C" int porthole_qt_dialog_exec(void *object,int (*original)(void *)) {
    NativeFilePolicy policy(static_cast<QDialog *>(object));return original(object);
}
extern "C" void porthole_qt_set_visible(void *object,bool visible,void (*original)(void *,bool)) {
    if(!visible){original(object,visible);return;}
    NativeFilePolicy policy(static_cast<QWidget *>(object));original(object,visible);
}
extern "C" void porthole_qt_widget_show(void *object,void (*original)(void *)) {
    NativeFilePolicy policy(static_cast<QWidget *>(object));original(object);
}

// Intercept the public option setters before Qt6 creates a widget helper and
// invalidates its existing native-helper state. Clearing the flag only at
// show-time leaves accept() consulting a hidden widget selection instead.
extern "C" void porthole_qt_file_option(void *object,int option,bool on,void (*original)(void *,int,bool)) {
    if(option==int(QFileDialog::DontUseNativeDialog))on=false;
    original(object,option,on);
}
extern "C" void porthole_qt_file_options(void *object,int options,void (*original)(void *,int)) {
    original(object,options & ~int(QFileDialog::DontUseNativeDialog));
}
