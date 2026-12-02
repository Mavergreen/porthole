#include <QApplication>
#include "owner-ack.h"
#include <QFileDialog>
#include <QDialog>
#include <QTimer>
#include <QVariant>
#include <QFile>
#include <cstdio>
#include <QPointer>
#include <cstring>
int main(int argc,char **argv){
 QApplication app(argc,argv);QDialog ordinary;QTimer::singleShot(0,&ordinary,SLOT(accept()));if(ordinary.exec()!=QDialog::Accepted)return 9;
 if(argc>1&&std::strcmp(argv[1],"hide-reuse")==0){app.setQuitOnLastWindowClosed(false);
  QFileDialog dialog(0,QString::fromLatin1("Porthole probe: save"));OwnerAck ack([&]{dialog.hide();});dialog.setAcceptMode(QFileDialog::AcceptSave);
  if(dialog.exec()!=QDialog::Accepted)return 40;
  dialog.setWindowTitle(QString::fromLatin1("Porthole lifetime"));dialog.setAcceptMode(QFileDialog::AcceptOpen);
  if(dialog.exec()!=QDialog::Rejected||!dialog.selectedFiles().isEmpty())return 41;
  if(!ack.received)app.exec();if(!ack.received)return 42;puts("PASS Qt4 hide after accepted reuse resets result and selections");return 0;
 }
 if(argc>1&&std::strcmp(argv[1],"lifetime")==0){
  app.setQuitOnLastWindowClosed(false);QFileDialog *dialog=new QFileDialog(0,QString::fromLatin1("Porthole lifetime"));QPointer<QFileDialog> guard(dialog);
  OwnerAck ack([&]{if(guard)dialog->deleteLater();});dialog->show();app.exec();if(guard||!ack.received)return 10;puts("PASS Qt4 destroyed-owner lifetime");return 0;
 }

 const char *modes[]={"save","multiple","directory","cancel"};
 QFileDialog dialog;
 for(int i=0;i<4;i++){
  dialog.setWindowTitle(QString::fromLatin1("Porthole probe: ")+QString::fromLatin1(modes[i]));
  dialog.setOption(QFileDialog::DontUseNativeDialog,true);dialog.setAcceptMode(i==0?QFileDialog::AcceptSave:QFileDialog::AcceptOpen);
  dialog.setFileMode(i==1?QFileDialog::ExistingFiles:i==2?QFileDialog::Directory:i==0?QFileDialog::AnyFile:QFileDialog::ExistingFile);
  dialog.setNameFilter(QString::fromLatin1("Text files (*.txt)"));
  int response=dialog.exec();
  if(i==3){if(response!=QDialog::Rejected)return 1;}
  else{
   if(response!=QDialog::Accepted)return 2;QStringList files=dialog.selectedFiles();if(files.count()!=(i==1?2:1))return 3;
   for(int j=0;j<files.count();j++)if(!files[j].startsWith(QString::fromLatin1("/Mac/")))return 4;
   if(i==0){QFile output(files[0]);if(!output.open(QIODevice::WriteOnly))return 5;output.write("synthetic Qt4 save\n");}
  }
 }
 puts("PASS Qt4 unrelated dialog and Save/multiple/directory/cancel contracts");return 0;
}
