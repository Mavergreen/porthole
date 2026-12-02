/* KDialog's QUrl formatting is part of its public stdout contract. */
#include <QCoreApplication>
#include <QUrl>
#include <cstdio>
int main(int argc,char **argv){
 QCoreApplication app(argc,argv);if(argc<4)return 2;
 bool display=QByteArray(argv[1])=="display",separate=QByteArray(argv[2])=="separate",multiple=QByteArray(argv[2])=="multiple";
 for(int i=3;i<argc;i++){
  QUrl url=QUrl::fromLocalFile(QString::fromLocal8Bit(argv[i]));QByteArray value=(display?url.toDisplayString():url.toString()).toLocal8Bit();
  std::fwrite(value.constData(),1,value.size(),stdout);std::fputc(multiple?' ':'\n',stdout);
  if(!multiple&&!separate)break;
 }
 if(multiple)std::fputc('\n',stdout);
 return std::ferror(stdout)?2:0;
}
