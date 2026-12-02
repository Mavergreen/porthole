/* Public KFileWidget API. Only a dialog consisting of a chooser and standard
 * buttons is adapted; embedded browsers and custom forms retain their UI. */
#include <cstdio>
#include <QApplication>
#include <QDialog>
#include <QDialogButtonBox>
#include <QLayout>
#include <QJsonDocument>
#include <QJsonObject>
#include <QJsonArray>
#include <QPointer>
#include <QProcess>
#include <QTimer>
#include <QEventLoop>
#include <QEvent>
#include <QUrl>
#include <KFileWidget>
#include <KFileFilterCombo>
#include <KFile>
#include <KUrlComboBox>
#include <QVariant>
#include <QFileInfo>
#include <new>
#if QT_VERSION >= QT_VERSION_CHECK(6,0,0)
#include <KFileFilter>
#endif
namespace {
const char *active="_porthole_kio_request";
bool chooserLayout(QLayout *layout,KFileWidget *widget) {
 if(!layout)return false;
 for(int i=0;i<layout->count();++i){QLayoutItem *item=layout->itemAt(i);if(item->layout()){if(!chooserLayout(item->layout(),widget))return false;}else if(item->widget()&&item->widget()!=widget&&!qobject_cast<QDialogButtonBox *>(item->widget()))return false;}
 return true;
}
bool containsChooser(QLayout *layout,KFileWidget *widget){if(!layout)return false;for(int i=0;i<layout->count();i++){auto item=layout->itemAt(i);if(item->widget()==widget||(item->layout()&&containsChooser(item->layout(),widget)))return true;}return false;}
KFileWidget *chooser(QDialog *dialog){
 auto widgets=dialog->findChildren<KFileWidget *>();if(widgets.size()!=1)return nullptr;auto widget=widgets.first();
 if(!chooserLayout(dialog->layout(),widget)||!containsChooser(dialog->layout(),widget)||widget->property("_porthole_kio_accessory").toBool())return nullptr;
 auto schemes=widget->supportedSchemes();return schemes.isEmpty()||schemes.contains("file")?widget:nullptr;
}
#if QT_VERSION < QT_VERSION_CHECK(6,0,0)
QJsonArray filter(const QString &value){int split=value.indexOf('|');QString pattern=split>=0?value.left(split):value,label=split>=0?value.mid(split+1):value;QJsonArray rules;for(const QString &p:pattern.split(' ',Qt::SkipEmptyParts))rules.append(QJsonArray{p.contains('/')?1:0,p});return QJsonArray{label,rules};}
#else
QJsonArray filter(const KFileFilter &value){QJsonArray rules;for(const QString &p:value.filePatterns())rules.append(QJsonArray{0,p});for(const QString &p:value.mimePatterns())rules.append(QJsonArray{1,p});return QJsonArray{value.label(),rules};}
#endif
QByteArray request(QDialog *dialog,KFileWidget *widget){
 bool save=widget->operationMode()==KFileWidget::Saving;
 QJsonObject options{{"multiple",bool(widget->mode()&KFile::Files)},{"directory",bool(widget->mode()&KFile::Directory)&&!(widget->mode()&(KFile::File|KFile::Files))},{"current_folder",widget->baseUrl().toLocalFile()}};
 if(widget->mode()&KFile::Directory){options.insert("choose_directories",true);options.insert("choose_files",bool(widget->mode()&(KFile::File|KFile::Files)));}
 if(save){QString name=widget->locationEdit()->currentText();if(!name.isEmpty()&&!name.contains('/')&&!name.startsWith('"'))options.insert("current_name",name);}
 QJsonArray filters;for(const auto &f:widget->filterWidget()->filters())filters.append(filter(f));
 if(!filters.isEmpty()){options.insert("filters",filters);options.insert("current_filter",filter(widget->filterWidget()->currentFilter()));}
 QString parent=dialog->parentWidget()?QStringLiteral("x11:")+QString::number(dialog->parentWidget()->window()->winId(),16):QString();
 return QJsonDocument(QJsonObject{{"operation",save?"SaveFile":"OpenFile"},{"title",dialog->windowTitle()},{"parent",parent},{"options",options}}).toJson(QJsonDocument::Compact);
}
class Request:public QObject {
 QPointer<QDialog> dialog;QPointer<KFileWidget> widget;QProcess *process;QTimer timer;bool hidden;QEventLoop *loop=nullptr;
 bool eventFilter(QObject *,QEvent *event) override {
  if(event->type()==QEvent::Hide&&dialog&&dialog->property(active).toBool()){dialog->setProperty(active,false);timer.stop();process->kill();dialog->setAttribute(Qt::WA_DontShowOnScreen,hidden);if(loop)loop->quit();loop=nullptr;setParent(qApp);deleteLater();}
  return false;
 }
 void finish(){
  timer.stop();QPointer<QDialog> target=dialog;QPointer<KFileWidget> file=widget;setParent(qApp);
  QJsonDocument doc=QJsonDocument::fromJson(process->readAllStandardOutput());auto result=doc.object();int code=result.value("response").toInt(2);QList<QUrl> urls;
  for(const auto &v:result.value("files").toArray()){QString p=v.toString();if(!p.startsWith("/Mac/")||p.split('/').contains("..")||p.contains(QChar(0))){code=2;break;}urls.append(QUrl::fromLocalFile(p));}
  if(target&&file){
   target->setProperty(active,false);
   if(code==0&&!urls.isEmpty()){
    auto combo=file->filterWidget();QString selected=result.value("current_filter").toArray().at(0).toString();
    for(const auto &f:combo->filters())if(filter(f).at(0).toString()==selected){combo->setCurrentFilter(f);break;}
    QStringList paths;for(const auto &url:urls)paths<<url.toLocalFile();
    file->setProperty("_porthole_kio_files",paths);file->setProperty("_porthole_kio_ready",true);
    // The Mac has already confirmed this exact path. Running slotOk here can
    // append a KDE extension after that confirmation, changing the write target.
    QMetaObject::invokeMethod(file,"accepted",Qt::DirectConnection);
   }else {file->setProperty("_porthole_kio_ready",true);file->setProperty("_porthole_kio_files",QStringList());target->reject();}
   if(target)target->setAttribute(Qt::WA_DontShowOnScreen,hidden);
  }
  if(!target||!target->isVisible()){if(loop)loop->quit();loop=nullptr;deleteLater();}
  else setParent(target);
 }
public:
 Request(QDialog *target,KFileWidget *file):QObject(target),dialog(target),widget(file),process(new QProcess(this)),hidden(target->testAttribute(Qt::WA_DontShowOnScreen)){
  setObjectName("porthole-kio-request");target->installEventFilter(this);
  file->setProperty("_porthole_kio_ready",false);file->setProperty("_porthole_kio_files",QStringList());
  QObject::connect(file,&QObject::destroyed,this,[this]{if(dialog)dialog->reject();});QObject::connect(target,&QDialog::finished,this,[this]{if(loop)loop->quit();loop=nullptr;deleteLater();});target->setProperty(active,true);target->setResult(QDialog::Rejected);QByteArray json=request(target,file);
  target->setAttribute(Qt::WA_DontShowOnScreen,true);target->QDialog::setVisible(true);
  QString client=QString::fromLocal8Bit(qgetenv("PORTHOLE_FILE_DIALOG_CLIENT"));if(client.isEmpty())client="/usr/local/bin/porthole-file-dialog";
  process->start("python3",QStringList{client,"--direct-json"});process->write(json);process->closeWriteChannel();
  QObject::connect(&timer,&QTimer::timeout,this,[this]{if(process->state()==QProcess::NotRunning)finish();});timer.start(10);
 }
 void wait(QEventLoop *value){loop=value;}
 ~Request(){if(loop)loop->quit();if(process->state()!=QProcess::NotRunning){process->setParent(qApp);QObject::connect(process,QOverload<int,QProcess::ExitStatus>::of(&QProcess::finished),process,&QObject::deleteLater);process->kill();}}
};
Request *start(QDialog *dialog,KFileWidget *widget){if(dialog->property(active).toBool())return dynamic_cast<Request *>(dialog->findChild<QObject *>("porthole-kio-request"));return new Request(dialog,widget);}
}
extern "C" bool porthole_kio_dialog_exec(void *object,int *result,int (*original)(void *)){
 auto dialog=static_cast<QDialog *>(object);auto widget=chooser(dialog);if(!widget)return false;
 if(dialog->property("_porthole_kio_dialog_executing").toBool()){*result=QDialog::Rejected;return true;}
 dialog->setProperty("_porthole_kio_dialog_executing",true);QPointer<QDialog> guard(dialog);
 auto pending=start(dialog,widget);
 // Qt owns the modal loop and its recursion guard, including locally bound
 // virtual exec() calls that do not pass through the ELF interposer.
 *result=pending?original(object):int(QDialog::Rejected);
 if(guard)dialog->setProperty("_porthole_kio_dialog_executing",false);
 return true;
}

extern "C" bool porthole_kio_show(void *object){auto dialog=qobject_cast<QDialog *>(static_cast<QWidget *>(object));if(!dialog)return false;auto widget=chooser(dialog);if(!widget)return false;start(dialog,widget);return true;}
extern "C" void porthole_kio_accessory(void *object,bool value){static_cast<KFileWidget *>(object)->setProperty("_porthole_kio_accessory",value);}
extern "C" bool porthole_kio_accept(void *object){
 auto widget=static_cast<KFileWidget *>(object);if(!widget->property("_porthole_kio_ready").toBool())return false;
 auto paths=widget->property("_porthole_kio_files").toStringList();
 if(!paths.isEmpty())KFileWidget::setStartDir(QUrl::fromLocalFile(QFileInfo(paths.first()).absolutePath()));
 if(!(widget->mode()&KFile::Files)&&!paths.isEmpty())QMetaObject::invokeMethod(widget,"fileSelected",Qt::DirectConnection,Q_ARG(QUrl,QUrl::fromLocalFile(paths.first())));
 return true;
}
extern "C" bool porthole_kio_result(void *result,void *object,int kind){
 auto widget=static_cast<KFileWidget *>(object);if(!widget->property("_porthole_kio_ready").toBool())return false;
 auto paths=widget->property("_porthole_kio_files").toStringList();QList<QUrl> urls;for(const auto &path:paths)urls<<QUrl::fromLocalFile(path);
 if(kind==0)new(result)QList<QUrl>(urls);
 else if(kind==1)new(result)QUrl(urls.isEmpty()?QUrl():urls.first());
 else if(kind==2)new(result)QStringList(paths);
 else new(result)QString(paths.isEmpty()?QString():paths.first());
 return true;
}
