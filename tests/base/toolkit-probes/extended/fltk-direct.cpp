#include <FL/Fl.H>
#include <FL/Fl_Window.H>
#include <FL/Fl_File_Chooser.H>
#include <cstdio>
#include <cstring>
#include <cstdlib>
static int callbacks=0;
static void selected(Fl_File_Chooser *chooser,void *){if(chooser->count()>0)callbacks++;}
int main(int argc,char **argv){Fl_Window mainWindow(200,100,"Fixture main window");mainWindow.show();
 if(argc>1&&strcmp(argv[1],"run-loop")==0){
  Fl_File_Chooser chooser(getenv("PORTHOLE_CHOOSER_FIXTURE"),"*.txt",Fl_File_Chooser::SINGLE,"Porthole probe: open");
  chooser.callback([](Fl_File_Chooser *file,void *data){if(file->count()==1)static_cast<Fl_Window *>(data)->hide();},&mainWindow);
  Fl::add_timeout(.01,[](void *data){static_cast<Fl_File_Chooser *>(data)->show();},&chooser);
  Fl::run();if(chooser.count()!=1)return 9;puts("PASS FLTK chooser opened from an already running main loop");return 0;
 }
 const char *modes[]={"save","multiple","directory","cancel"};
 Fl_File_Chooser chooser(getenv("PORTHOLE_CHOOSER_FIXTURE"),"Text(*.txt)\tAll(*)",Fl_File_Chooser::SINGLE,"Fixture");
 chooser.callback(selected);
 for(int i=0;i<4;i++){
  char title[80];snprintf(title,sizeof title,"Porthole probe: %s",modes[i]);chooser.label(title);
  chooser.type(i==0?Fl_File_Chooser::CREATE:i==1?Fl_File_Chooser::MULTI:i==2?Fl_File_Chooser::DIRECTORY:Fl_File_Chooser::SINGLE);
  chooser.filter("Text(*.txt)\tAll(*)");chooser.filter_value(0);callbacks=0;chooser.show();while(chooser.shown()){int active=Fl::wait();if(!active&&mainWindow.shown())return 8;}
  if(chooser.count()!=(i==3?0:i==1?2:1)||callbacks!=(i==3?0:1))return 1;
  if(i!=3&&chooser.filter_value()!=1)return 4;
  for(int j=1;j<=chooser.count();j++)if(!chooser.value(j)||strncmp(chooser.value(j),"/Mac/",5)!=0)return 2;
  if(i==0){FILE *file=fopen(chooser.value(),"wb");if(!file)return 3;fputs("synthetic traditional FLTK save\n",file);fclose(file);}
 }
 puts("PASS traditional FLTK modes, callbacks and chooser reuse");
}
