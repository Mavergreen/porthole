#include <QApplication>
#include "owner-ack.h"
#include <QDialog>
#include <QVBoxLayout>
#include <QPushButton>
#include <QFile>
#include <QTimer>
#include <QPointer>
#include <QDialogButtonBox>
#include <QLabel>
#include <QFileInfo>
#if QT_VERSION >= QT_VERSION_CHECK(6,0,0)
#include <KFileFilter>
#endif
#include <cstring>
#include <QUrl>
#include <KFileWidget>
#include <KFile>
#include <cstdio>
int main(int argc,char **argv){
 QApplication app(argc,argv);
 if(argc>1&&std::strcmp(argv[1],"mixed")==0){
  QDialog dialog;dialog.setWindowTitle("Porthole probe: directory");QVBoxLayout layout(&dialog);KFileWidget widget(QUrl(),&dialog);layout.addWidget(&widget);widget.setMode(KFile::File|KFile::Directory);
  QObject::connect(&widget,&KFileWidget::accepted,&dialog,[&]{widget.accept();dialog.accept();});
  if(dialog.exec()!=QDialog::Accepted||!QFileInfo(widget.selectedFile()).isDir())return 36;
  puts("PASS KIO mixed file and directory selection");return 0;
 }
 if(argc>1&&std::strcmp(argv[1],"suffix")==0){
  for(int i=0;i<2;i++){
   QDialog dialog;dialog.setWindowTitle("Porthole probe: save");QVBoxLayout layout(&dialog);KFileWidget widget(QUrl::fromLocalFile(QString::fromUtf8(qgetenv("PORTHOLE_CHOOSER_FIXTURE"))),&dialog);layout.addWidget(&widget);
   widget.setMode(KFile::File);widget.setOperationMode(KFileWidget::Saving);
#if QT_VERSION < QT_VERSION_CHECK(6,0,0)
   widget.setFilter("*.tar.gz|Archives");
#else
   widget.setFilters({KFileFilter("Archives",{"*.tar.gz"},{})});
#endif
   QString path=QString::fromUtf8(qgetenv("PORTHOLE_CHOOSER_FIXTURE"))+(i?"/report.":"/report");widget.setSelectedUrl(QUrl::fromLocalFile(path));
   QFile collision(path+".tar.gz");if(!collision.open(QIODevice::WriteOnly))return 30;collision.write("KEEP");collision.close();
   int signalCount=0;QObject::connect(&widget,&KFileWidget::fileSelected,&dialog,[&](const QUrl &url){signalCount++;if(url.toLocalFile()!=path)signalCount+=100;});
   QObject::connect(&widget,&KFileWidget::accepted,&dialog,[&]{widget.accept();dialog.accept();});
   if(dialog.exec()!=QDialog::Accepted||widget.selectedFile()!=path||widget.selectedUrl().toLocalFile()!=path||widget.selectedFiles()!=QStringList{path}||signalCount!=1)return 31;
   if(!collision.open(QIODevice::ReadOnly)||collision.readAll()!="KEEP")return 32;
  }
  puts("PASS KIO exact approved suffix and terminal-dot targets");return 0;
 }
 if(argc>1&&std::strcmp(argv[1],"scope")==0){
  for(int i=0;i<3;i++){
   QDialog dialog;QVBoxLayout layout(&dialog);KFileWidget widget(QUrl(),&dialog);
   if(i!=0)layout.addWidget(&widget);
   if(i==1)widget.setCustomWidget(new QLabel("Custom control"));
   if(i==2)widget.setSupportedSchemes({"sftp"});
   QTimer::singleShot(0,&dialog,&QDialog::accept);if(dialog.exec()!=QDialog::Accepted||dialog.property("_porthole_kio_request").toBool()||dialog.testAttribute(Qt::WA_DontShowOnScreen))return 33;
  }
  puts("PASS KIO scope preserves cached choosers, accessories and remote-only dialogs");return 0;
 }
 if(argc>1&&std::strcmp(argv[1],"child-lifetime")==0){
  QDialog dialog;dialog.setWindowTitle("Porthole lifetime");QVBoxLayout layout(&dialog);auto widget=new KFileWidget(QUrl(),&dialog);layout.addWidget(widget);
  app.setQuitOnLastWindowClosed(false);QCoreApplication::setQuitLockEnabled(false);int nested=12345;OwnerAck ack([&]{nested=dialog.exec();widget->deleteLater();});int outer=dialog.exec();if(!ack.received)app.exec();
  puts("OWNER_EXIT");std::fflush(stdout);if(!ack.received||dialog.isVisible()||nested>QDialog::Rejected||outer!=QDialog::Rejected)return 34;puts("PASS KIO child destruction and recursive exec");return 0;
 }
 if(argc>1&&std::strcmp(argv[1],"lifetime")==0){
  QDialog dialog;dialog.setWindowTitle("Porthole lifetime");QVBoxLayout layout(&dialog);KFileWidget widget(QUrl::fromLocalFile(QString::fromUtf8(qgetenv("PORTHOLE_CHOOSER_FIXTURE"))),&dialog);layout.addWidget(&widget);
  app.setQuitOnLastWindowClosed(false);QCoreApplication::setQuitLockEnabled(false);OwnerAck ack([&]{dialog.reject();});dialog.show();app.exec();if(!ack.received)return 37;puts("OWNER_EXIT");std::fflush(stdout);puts("PASS KIO hidden-owner lifetime");return 0;
 }
 const char *modes[]={"save","multiple","directory","cancel"};
 for(int i=0;i<4;i++){
  QDialog dialog;dialog.setWindowTitle(QStringLiteral("Porthole probe: ")+modes[i]);QVBoxLayout layout(&dialog);
  KFileWidget widget(QUrl::fromLocalFile(QString::fromUtf8(qgetenv("PORTHOLE_CHOOSER_FIXTURE"))),&dialog);layout.addWidget(&widget);
  widget.setOperationMode(i==0?KFileWidget::Saving:KFileWidget::Opening);
  widget.setMode(i==1?KFile::Files|KFile::ExistingOnly:i==2?KFile::Directory|KFile::ExistingOnly:i==0?KFile::File:KFile::File|KFile::ExistingOnly);
  QObject::connect(&widget,&KFileWidget::accepted,&dialog,[&]{widget.accept();dialog.accept();});
  QObject::connect(widget.cancelButton(),&QPushButton::clicked,&dialog,&QDialog::reject);
  int result=dialog.exec();
  if(i==3){if(result!=QDialog::Rejected)return 1;}
  else{
   if(result!=QDialog::Accepted)return 2;QList<QUrl> files=widget.selectedUrls();if(files.size()!=(i==1?2:1))return 3;
   for(const QUrl &file:files)std::fprintf(stderr,"KIO result %s\n",file.toEncoded().constData());
   for(const QUrl &file:files)if(!file.toLocalFile().startsWith(QStringLiteral("/Mac/")))return 4;
   if(i==0){QFile output(files[0].toLocalFile());if(!output.open(QIODevice::WriteOnly))return 5;output.write("synthetic KIO save\n");}
  }
 }
 puts("PASS KIO Save/multiple/directory/cancel public contracts");return 0;
}
