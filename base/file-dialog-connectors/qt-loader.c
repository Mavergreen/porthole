#define _GNU_SOURCE
#include <dlfcn.h>
#include <link.h>
#include <stdbool.h>
#include <stdio.h>
#include <string.h>
#include <stdlib.h>
/* These wrappers have primitive, identical public C++ ABI signatures in Qt5/6.
 * Qt containers/objects are handled in the separately compiled major helper. */
typedef struct { const char *symbol;void *original;int major; } QtSymbol;
static int qt_library(struct dl_phdr_info *info,size_t size,void *data) {
    (void)size;
    const char *name=strrchr(info->dlpi_name,'/');name=name?name+1:info->dlpi_name;
    int major=strncmp(name,"libQt5Widgets.so",16)==0?5:(strncmp(name,"libQt6Widgets.so",16)==0?6:0);
    if(!major)return 0;
    void *handle=dlopen(info->dlpi_name,RTLD_LAZY|RTLD_NOLOAD);if(!handle)return 0;
    QtSymbol *result=data;result->original=dlsym(handle,result->symbol);result->major=major;dlclose(handle);
    return result->original!=NULL;
}
static void *helper(int major,const char *name) {
    static void *handles[7];
    if(major!=5&&major!=6)return NULL;
    if(!handles[major]) {
        char path[4096];const char *directory=getenv("PORTHOLE_QT_HELPER_DIR");if(!directory)directory="/usr/local/lib";
        int n=snprintf(path,sizeof(path),"%s/porthole-qt%d-chooser.so",directory,major);
        if(n<0||n>=(int)sizeof(path))return NULL;
        handles[major]=dlopen(path,RTLD_NOW|RTLD_LOCAL);
    }
    return handles[major]?dlsym(handles[major],name):NULL;
}
int qt_exec(void *object) __asm__("_ZN7QDialog4execEv");
int qt_exec(void *object) {
    QtSymbol symbol={"_ZN7QDialog4execEv",NULL,0};dl_iterate_phdr(qt_library,&symbol);
    if(!symbol.original)return 0;
    int (*adapter)(void *,int (*)(void *))=helper(symbol.major,"porthole_qt_dialog_exec");
    return adapter?adapter(object,symbol.original):((int (*)(void *))symbol.original)(object);
}
void qt_file_visible(void *object,bool visible) __asm__("_ZN11QFileDialog10setVisibleEb");
void qt_file_visible(void *object,bool visible) {
    QtSymbol symbol={"_ZN11QFileDialog10setVisibleEb",NULL,0};dl_iterate_phdr(qt_library,&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,bool,void (*)(void *,bool))=helper(symbol.major,"porthole_qt_set_visible");
    if(adapter)adapter(object,visible,symbol.original);else((void (*)(void *,bool))symbol.original)(object,visible);
}
void qt_widget_show(void *object) __asm__("_ZN7QWidget4showEv");
void qt_widget_show(void *object) {
    QtSymbol symbol={"_ZN7QWidget4showEv",NULL,0};dl_iterate_phdr(qt_library,&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,void (*)(void *))=helper(symbol.major,"porthole_qt_widget_show");
    if(adapter)adapter(object,symbol.original);else((void (*)(void *))symbol.original)(object);
}

static void qt_app_construct(void *object,int *argc,char **argv,int flags,const char *symbol_name) {
    QtSymbol symbol={symbol_name,NULL,0};dl_iterate_phdr(qt_library,&symbol);
    // QApplication lives in QtWidgets. Its public constructor has the same
    // primitive arguments in both supported majors.
    if(!symbol.original)return;
    ((void (*)(void *,int *,char **,int))symbol.original)(object,argc,argv,flags);
    void (*initialize)(void)=helper(symbol.major,"porthole_qt_initialize_chooser");
    if(initialize)initialize();
}
void qt_app_c1(void *o,int *argc,char **argv,int flags) __asm__("_ZN12QApplicationC1ERiPPci");
void qt_app_c1(void *o,int *argc,char **argv,int flags){qt_app_construct(o,argc,argv,flags,"_ZN12QApplicationC1ERiPPci");}
void qt_app_c2(void *o,int *argc,char **argv,int flags) __asm__("_ZN12QApplicationC2ERiPPci");
void qt_app_c2(void *o,int *argc,char **argv,int flags){qt_app_construct(o,argc,argv,flags,"_ZN12QApplicationC2ERiPPci");}

void qt_file_option(void *object,int option,bool on) __asm__("_ZN11QFileDialog9setOptionENS_6OptionEb");
void qt_file_option(void *object,int option,bool on) {
    QtSymbol symbol={"_ZN11QFileDialog9setOptionENS_6OptionEb",NULL,0};dl_iterate_phdr(qt_library,&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,int,bool,void (*)(void *,int,bool))=helper(symbol.major,"porthole_qt_file_option");
    if(adapter)adapter(object,option,on,symbol.original);else((void (*)(void *,int,bool))symbol.original)(object,option,on);
}
void qt_file_options(void *object,int options) __asm__("_ZN11QFileDialog10setOptionsE6QFlagsINS_6OptionEE");
void qt_file_options(void *object,int options) {
    QtSymbol symbol={"_ZN11QFileDialog10setOptionsE6QFlagsINS_6OptionEE",NULL,0};dl_iterate_phdr(qt_library,&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,int,void (*)(void *,int))=helper(symbol.major,"porthole_qt_file_options");
    if(adapter)adapter(object,options,symbol.original);else((void (*)(void *,int))symbol.original)(object,options);
}
