/* Qt4 public APIs only. No portal plugin or private Qt layout is required. */
#include <QApplication>
#include <QFileDialog>
#include <QFileInfo>
#include <QDir>
#include <QDialog>
#include <QEventLoop>
#include <QEvent>
#include <QPointer>
#include <QProcess>
#include <QRegExp>
#include <QTimerEvent>
#include <QVariant>
#include <new>
#include <cstdio>

namespace {
const char *activeKey="_porthole_file_dialog_active";
const char *readyKey="_porthole_file_dialog_result_ready";
const char *filesKey="_porthole_file_dialog_files";
const char *filterKey="_porthole_file_dialog_filter";
QString quote(const QString &value) {
    QString result=QString::fromLatin1("\"");
    for(int i=0;i<value.size();i++) {
        QChar c=value[i];
        if(c=='"'||c=='\\'){result+='\\';result+=c;}
        else if(c.unicode()<32)result+=QString::fromLatin1("\\u%1").arg(c.unicode(),4,16,QChar('0'));
        else result+=c;
    }
    return result+'"';
}
QString filter(const QString &value) {
    QRegExp group(QString::fromLatin1("\\(([^()]*)\\)"));
    QString patterns=group.indexIn(value)>=0?group.cap(1):QString::fromLatin1("*");
    QStringList entries=patterns.split(QRegExp(QString::fromLatin1("\\s+")),QString::SkipEmptyParts),rules;
    for(int i=0;i<entries.size();i++)rules<<QString::fromLatin1("[0,")+quote(entries[i])+']';
    return '['+quote(value)+",["+rules.join(QString::fromLatin1(","))+"]]";
}
QByteArray request(QFileDialog *dialog) {
    bool save=dialog->acceptMode()==QFileDialog::AcceptSave;
    bool directory=dialog->fileMode()==QFileDialog::Directory||dialog->fileMode()==QFileDialog::DirectoryOnly;
    QStringList options;
    options<<QString::fromLatin1("\"multiple\":")+(dialog->fileMode()==QFileDialog::ExistingFiles?"true":"false");
    options<<QString::fromLatin1("\"directory\":")+(directory?"true":"false");
    options<<QString::fromLatin1("\"current_folder\":")+quote(dialog->directory().absolutePath());
    if(save&&!dialog->selectedFiles().isEmpty()) {
        QFileInfo selected(dialog->selectedFiles().first());QString name=selected.fileName();
        if(!selected.isDir()&&!name.isEmpty())options<<QString::fromLatin1("\"current_name\":")+quote(name);
    }
    if(save&&!dialog->defaultSuffix().isEmpty())options<<QString::fromLatin1("\"default_extension\":")+quote(dialog->defaultSuffix());
    QStringList filters;
    QStringList names=dialog->nameFilters();for(int i=0;i<names.size();i++)filters<<filter(names.at(i));
    if(!filters.isEmpty())options<<QString::fromLatin1("\"filters\":[")+filters.join(QString::fromLatin1(","))+']';
    if(!dialog->selectedNameFilter().isEmpty())options<<QString::fromLatin1("\"current_filter\":")+filter(dialog->selectedNameFilter());
    QWidget *parent=dialog->parentWidget();
    QString identity=parent?QString::fromLatin1("x11:")+QString::number((qulonglong)parent->window()->winId(),16):QString();
    return (QString::fromLatin1("{\"operation\":")+quote(save?QString::fromLatin1("SaveFile"):QString::fromLatin1("OpenFile"))+",\"title\":"+quote(dialog->windowTitle())+",\"parent\":"+quote(identity)+",\"options\":{"+options.join(QString::fromLatin1(","))+"}}").toUtf8();
}
class Request : public QObject {
    QPointer<QFileDialog> dialog;
    QProcess *process;
    QEventLoop *loop;
    bool previousHidden;
protected:
    bool eventFilter(QObject *,QEvent *event) {
        if(event->type()==QEvent::Hide&&dialog&&dialog->property(activeKey).toBool()) {
            dialog->setProperty(activeKey,false);dialog->setProperty(readyKey,true);dialog->setProperty(filesKey,QStringList());process->kill();if(timerId){killTimer(timerId);timerId=0;}
            if(loop)loop->quit();
            loop=0;dialog->setAttribute(Qt::WA_DontShowOnScreen,previousHidden);setParent(qApp);deleteLater();
        }
        return false;
    }
    void timerEvent(QTimerEvent *) {
        if(process->state()!=QProcess::NotRunning)return;
        killTimer(timerId);timerId=0;
        int status=2;QStringList files;QString selectedFilter;
        QByteArray output=process->readAllStandardOutput();
        QList<QByteArray> lines=output.size()<=1048576?output.split('\n'):QList<QByteArray>();
        if(process->exitStatus()==QProcess::NormalExit&&process->exitCode()==0&&!lines.isEmpty()) {
            bool ok=false;status=lines.takeFirst().toInt(&ok);if(!ok||status<0||status>2)status=2;
            for(int index=0;index<lines.size();index++) {
                QByteArray line=lines.at(index);
                
                if(line.startsWith("P ")){QString path=QString::fromUtf8(QByteArray::fromBase64(line.mid(2)));if(!path.startsWith(QString::fromLatin1("/Mac/"))||path.split('/').contains(QString::fromLatin1(".."))||path.contains(QChar(0))){status=2;break;}files<<path;}
                else if(line.startsWith("F "))selectedFilter=QString::fromUtf8(QByteArray::fromBase64(line.mid(2)));
            }
            if(status==0&&(files.isEmpty()||files.size()>1024))status=2;
        }
        // A user callback may destroy the chooser synchronously. Keep this
        // completed request outside that ownership tree until deleteLater().
        QEventLoop *completedLoop=loop;loop=0;setParent(qApp);
        if(qgetenv("PORTHOLE_CHOOSER_DEBUG")=="1")std::fprintf(stderr,"Porthole Qt4 result status=%d paths=%d lines=%d\n",status,files.size(),lines.size());
        if(dialog) {
            if(status==0){dialog->setDirectory(QFileInfo(files.first()).isDir()?files.first():QFileInfo(files.first()).absolutePath());if(files.size()==1)dialog->selectFile(files.first());if(!selectedFilter.isEmpty())dialog->selectNameFilter(selectedFilter);}
            dialog->setProperty(activeKey,false);
            dialog->setProperty(readyKey,true);
            dialog->setProperty(filesKey,status==0?files:QStringList());
            dialog->setProperty(filterKey,selectedFilter);
            if(status==0) {
                QMetaObject::invokeMethod(dialog,"filesSelected",Qt::DirectConnection,Q_ARG(QStringList,files));
                if(files.size()==1)QMetaObject::invokeMethod(dialog,"fileSelected",Qt::DirectConnection,Q_ARG(QString,files.first()));
            }
            if(dialog)dialog->QDialog::done(status==0?QDialog::Accepted:QDialog::Rejected);
            if(dialog)dialog->setAttribute(Qt::WA_DontShowOnScreen,previousHidden);
        }
        if(completedLoop)completedLoop->quit();
        deleteLater();
    }
public:
    int timerId;
    explicit Request(QFileDialog *target):QObject(target),dialog(target),process(new QProcess(this)),loop(0),previousHidden(target->testAttribute(Qt::WA_DontShowOnScreen)),timerId(0) {
        setObjectName(QString::fromLatin1("porthole-file-dialog-request"));target->installEventFilter(this);
        target->setResult(QDialog::Rejected);
        target->setProperty(readyKey,false);
        QByteArray json=request(target);target->setProperty(activeKey,true);
        target->setProperty(filesKey,QStringList());target->setProperty(filterKey,QString());
        target->setAttribute(Qt::WA_DontShowOnScreen,true);target->QDialog::setVisible(true);
        QString client=QString::fromLocal8Bit(qgetenv("PORTHOLE_FILE_DIALOG_CLIENT"));if(client.isEmpty())client=QString::fromLatin1("/usr/local/bin/porthole-file-dialog");
        process->setProcessChannelMode(QProcess::SeparateChannels);
        process->start(QString::fromLatin1("python3"),QStringList()<<client<<QString::fromLatin1("--direct-base64"));
        process->write(json);process->closeWriteChannel();timerId=startTimer(10);
    }
    void wait(QEventLoop *value){loop=value;}
    ~Request(){if(loop)loop->quit();if(process->state()!=QProcess::NotRunning){process->setParent(qApp);QObject::connect(process,SIGNAL(finished(int,QProcess::ExitStatus)),process,SLOT(deleteLater()));process->kill();} }
};
Request *start(QFileDialog *dialog) {
    if(dialog->property(activeKey).toBool())return dynamic_cast<Request *>(dialog->findChild<QObject *>(QString::fromLatin1("porthole-file-dialog-request")));
    return new Request(dialog);
}
}
extern "C" int porthole_qt_dialog_exec(void *object,int (*original)(void *)) {
    QFileDialog *dialog=qobject_cast<QFileDialog *>(static_cast<QDialog *>(object));if(!dialog)return original(object);
    if(dialog->property("_porthole_file_dialog_executing").toBool())return QDialog::Rejected;
    QPointer<QFileDialog> guard(dialog);dialog->setProperty("_porthole_file_dialog_executing",true);
    QEventLoop loop;Request *pending=start(dialog);if(pending){pending->wait(&loop);loop.exec();}
    if(!guard)return QDialog::Rejected;
    dialog->setProperty("_porthole_file_dialog_executing",false);return dialog->result();
}
extern "C" void porthole_qt_set_visible(void *object,bool visible,void (*original)(void *,bool)) {
    QFileDialog *dialog=qobject_cast<QFileDialog *>(static_cast<QWidget *>(object));
    if(!dialog){original(object,visible);return;}
    if(visible){start(dialog);return;}
    Request *pending=dynamic_cast<Request *>(dialog->findChild<QObject *>(QString::fromLatin1("porthole-file-dialog-request")));
    if(pending&&dialog->property(activeKey).toBool()){dialog->setProperty(activeKey,false);dialog->setProperty(readyKey,true);dialog->setProperty(filesKey,QStringList());delete pending;}
    original(object,false);
}
extern "C" void porthole_qt_widget_show(void *object,void (*original)(void *)) {
    QFileDialog *dialog=qobject_cast<QFileDialog *>(static_cast<QWidget *>(object));if(dialog)start(dialog);else original(object);
}
extern "C" void porthole_qt4_selected_files(void *result,void *object,void (*original)(void *,void *)) {
    QFileDialog *dialog=static_cast<QFileDialog *>(object);
    if(dialog->property(readyKey).toBool())new(result)QStringList(dialog->property(filesKey).toStringList());else original(result,object);
}
extern "C" void porthole_qt4_selected_filter(void *result,void *object,void (*original)(void *,void *)) {
    QFileDialog *dialog=static_cast<QFileDialog *>(object);
    if(dialog->property(readyKey).toBool()&&!dialog->property(filterKey).toString().isEmpty())new(result)QString(dialog->property(filterKey).toString());else original(result,object);
}

extern "C" void porthole_qt4_reset_result(void *object){static_cast<QFileDialog *>(object)->setProperty(readyKey,false);}

namespace {
class ShowPolicy:public QObject {
public:
 explicit ShowPolicy(QObject *parent):QObject(parent){}
 bool eventFilter(QObject *object,QEvent *event){
  if(event->type()==QEvent::Show){QFileDialog *dialog=qobject_cast<QFileDialog *>(object);if(dialog&&!dialog->property(activeKey).toBool())start(dialog);}
  return false;
 }
};
}
extern "C" void porthole_qt_initialize_chooser(){static bool installed=false;if(!installed&&qApp){installed=true;qApp->installEventFilter(new ShowPolicy(qApp));}}
