#include <FL/Fl.H>
#include <FL/Fl_Native_File_Chooser.H>
#include <cstdio>
#include <cstring>
#include <sys/stat.h>
int main(int argc,char **argv){
 if(argc>1&&strcmp(argv[1],"forced")==0)Fl::option(Fl::OPTION_FNFC_USES_GTK,false);
 const char *modes[]={"save","multiple","directory","cancel"};
 for(int i=0;i<4;i++){
  Fl_Native_File_Chooser chooser;char title[80];snprintf(title,sizeof title,"Porthole probe: %s",modes[i]);chooser.title(title);
  chooser.type(i==0?Fl_Native_File_Chooser::BROWSE_SAVE_FILE:i==1?Fl_Native_File_Chooser::BROWSE_MULTI_FILE:i==2?Fl_Native_File_Chooser::BROWSE_DIRECTORY:Fl_Native_File_Chooser::BROWSE_FILE);
  chooser.filter("Text\t*.txt");chooser.filter_value(chooser.filters());int result=chooser.show();
  if(i==3){if(result!=1)return 1;}
  else{
   if(result!=0)return 2;if(chooser.filter_value()!=1)return 7;if(chooser.count()!=(i==1?2:1))return 3;
   for(int j=0;j<chooser.count();j++)if(strncmp(chooser.filename(j),"/Mac/",5)!=0)return 4;
   if(i==0){FILE *f=fopen(chooser.filename(),"wb");if(!f)return 5;fputs("synthetic FLTK save\n",f);fclose(f);}
   if(i==2){struct stat st;if(stat(chooser.filename(),&st)!=0||!S_ISDIR(st.st_mode))return 6;}
  }
 }
 puts("PASS FLTK Native Save/multiple/directory/cancel contracts");return 0;
}
