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
    int major=(strncmp(name,"libQt5Widgets.so",16)==0||strncmp(name,"libQt5Gui.so",12)==0)?5:((strncmp(name,"libQt6Widgets.so",16)==0||strncmp(name,"libQt6Gui.so",12)==0)?6:strncmp(name,"libQtGui.so.4",13)==0?4:0);
    if(!major)return 0;
    void *handle=dlopen(info->dlpi_name,RTLD_LAZY|RTLD_NOLOAD);if(!handle)return 0;
    QtSymbol *result=data;result->original=dlsym(handle,result->symbol);result->major=major;dlclose(handle);
    return result->original!=NULL;
}
static void resolve_qt(QtSymbol *symbol) {
    dl_iterate_phdr(qt_library,symbol);
    // Unknown/future Qt libraries must retain their original behavior.
    if(!symbol->original)symbol->original=dlsym(RTLD_NEXT,symbol->symbol);
}
static void *helper(int major,const char *name) {
    static void *handles[7];
    if(major!=4&&major!=5&&major!=6)return NULL;
    if(!handles[major]) {
        char path[4096];const char *directory=getenv("PORTHOLE_QT_HELPER_DIR");if(!directory)directory="/usr/local/lib";
        int n=snprintf(path,sizeof(path),"%s/porthole-qt%d-chooser.so",directory,major);
        if(n<0||n>=(int)sizeof(path))return NULL;
        handles[major]=dlopen(path,RTLD_NOW|RTLD_LOCAL);
    }
    return handles[major]?dlsym(handles[major],name):NULL;
}
static void *kio_helper(int major,const char *name) {
    static void *handles[7];
    if(major!=5&&major!=6)return NULL;
    char library[80];snprintf(library,sizeof library,"libKF%dKIOFileWidgets.so.%d",major,major);
    void *loaded=dlopen(library,RTLD_LAZY|RTLD_NOLOAD);if(!loaded)return NULL;dlclose(loaded);
    if(!handles[major]){char path[4096];const char *directory=getenv("PORTHOLE_QT_HELPER_DIR");if(!directory)directory="/usr/local/lib";int n=snprintf(path,sizeof path,"%s/porthole-kio%d-chooser.so",directory,major);if(n<0||n>=(int)sizeof path)return NULL;handles[major]=dlopen(path,RTLD_NOW|RTLD_LOCAL);if(!handles[major]&&getenv("PORTHOLE_CHOOSER_DEBUG")&&strcmp(getenv("PORTHOLE_CHOOSER_DEBUG"),"1")==0)fprintf(stderr,"Porthole KDE helper: %s\n",dlerror());}
    return handles[major]?dlsym(handles[major],name):NULL;
}
#include "qt-ui-loader.inc"

void *porthole_qt_color_adapter(void)
{
    return helper(6, "porthole_qt6_color");
}

int qt_exec(void *object) __asm__("_ZN7QDialog4execEv");
int qt_exec(void *object) {
    QtSymbol symbol={"_ZN7QDialog4execEv",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return 0;
    int result = 0;
    if (qt_native_ui_exec(symbol.major, object, &result))
        return result;
    bool (*kio)(void *,int *,int (*)(void *))=kio_helper(symbol.major,"porthole_kio_dialog_exec");if(kio&&kio(object,&result,symbol.original))return result;
    int (*adapter)(void *,int (*)(void *))=helper(symbol.major,"porthole_qt_dialog_exec");
    return adapter?adapter(object,symbol.original):((int (*)(void *))symbol.original)(object);
}
void qt_file_visible(void *object,bool visible) __asm__("_ZN11QFileDialog10setVisibleEb");
void qt_file_visible(void *object,bool visible) {
    QtSymbol symbol={"_ZN11QFileDialog10setVisibleEb",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,bool,void (*)(void *,bool))=helper(symbol.major,"porthole_qt_set_visible");
    if(adapter)adapter(object,visible,symbol.original);else((void (*)(void *,bool))symbol.original)(object,visible);
}
void qt_widget_show(void *object) __asm__("_ZN7QWidget4showEv");
void qt_widget_show(void *object) {
    QtSymbol symbol={"_ZN7QWidget4showEv",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return;
    bool (*kio)(void *)=kio_helper(symbol.major,"porthole_kio_show");if(kio&&kio(object))return;
    void (*adapter)(void *,void (*)(void *))=helper(symbol.major,"porthole_qt_widget_show");
    if(adapter)adapter(object,symbol.original);else((void (*)(void *))symbol.original)(object);
}

static void qt_app_construct(void *object,int *argc,char **argv,int flags,const char *symbol_name) {
    QtSymbol symbol={symbol_name,NULL,0};resolve_qt(&symbol);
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
    QtSymbol symbol={"_ZN11QFileDialog9setOptionENS_6OptionEb",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,int,bool,void (*)(void *,int,bool))=helper(symbol.major,"porthole_qt_file_option");
    if(adapter)adapter(object,option,on,symbol.original);else((void (*)(void *,int,bool))symbol.original)(object,option,on);
}
void qt_file_options(void *object,int options) __asm__("_ZN11QFileDialog10setOptionsE6QFlagsINS_6OptionEE");
void qt_file_options(void *object,int options) {
    QtSymbol symbol={"_ZN11QFileDialog10setOptionsE6QFlagsINS_6OptionEE",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return;
    void (*adapter)(void *,int,void (*)(void *,int))=helper(symbol.major,"porthole_qt_file_options");
    if(adapter)adapter(object,options,symbol.original);else((void (*)(void *,int))symbol.original)(object,options);
}

/* The x86_64 C++ ABI returns these non-trivial values through a caller-owned
 * hidden first pointer. Only the matching typed Qt4 helper constructs them. */
void *qt_selected_files(void *result,void *object) __asm__("_ZNK11QFileDialog13selectedFilesEv");
void *qt_selected_files(void *result,void *object) {
    QtSymbol symbol={"_ZNK11QFileDialog13selectedFilesEv",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return result;
    void (*adapter)(void *,void *,void (*)(void *,void *))=symbol.major==4?helper(4,"porthole_qt4_selected_files"):NULL;
    if(adapter)adapter(result,object,symbol.original);else((void (*)(void *,void *))symbol.original)(result,object);
    return result;
}
void *qt_selected_filter(void *result,void *object) __asm__("_ZNK11QFileDialog18selectedNameFilterEv");
void *qt_selected_filter(void *result,void *object) {
    QtSymbol symbol={"_ZNK11QFileDialog18selectedNameFilterEv",NULL,0};resolve_qt(&symbol);
    if(!symbol.original)return result;
    void (*adapter)(void *,void *,void (*)(void *,void *))=symbol.major==4?helper(4,"porthole_qt4_selected_filter"):NULL;
    if(adapter)adapter(result,object,symbol.original);else((void (*)(void *,void *))symbol.original)(result,object);
    return result;
}

static void prepare_qml(int major) {
    static void *handles[7];
    if(major!=5&&major!=6)return;
    if(!handles[major]) {
        char path[4096];const char *directory=getenv("PORTHOLE_QT_HELPER_DIR");if(!directory)directory="/usr/local/lib";
        int n=snprintf(path,sizeof(path),"%s/porthole-qt%d-theme.so",directory,major);
        if(n<0||n>=(int)sizeof(path))return;
        handles[major]=dlopen(path,RTLD_NOW|RTLD_LOCAL);
    }
    void (*prepare)(void)=handles[major]?dlsym(handles[major],"porthole_qml_prepare_choosers"):NULL;
    if(prepare)prepare();
}
static void qt_gui_construct(void *object,int *argc,char **argv,int flags,const char *name){
    QtSymbol symbol={name,NULL,0};resolve_qt(&symbol);if(!symbol.original)return;
    ((void (*)(void *,int *,char **,int))symbol.original)(object,argc,argv,flags);
    prepare_qml(symbol.major);
}
void qt_gui_c1(void *o,int *argc,char **argv,int flags) __asm__("_ZN15QGuiApplicationC1ERiPPci");
void qt_gui_c1(void *o,int *argc,char **argv,int flags){qt_gui_construct(o,argc,argv,flags,"_ZN15QGuiApplicationC1ERiPPci");}
void qt_gui_c2(void *o,int *argc,char **argv,int flags) __asm__("_ZN15QGuiApplicationC2ERiPPci");
void qt_gui_c2(void *o,int *argc,char **argv,int flags){qt_gui_construct(o,argc,argv,flags,"_ZN15QGuiApplicationC2ERiPPci");}

static int kio_major(void){for(int major=5;major<=6;major++){char name[80];snprintf(name,sizeof name,"libKF%dKIOFileWidgets.so.%d",major,major);void *loaded=dlopen(name,RTLD_LAZY|RTLD_NOLOAD);if(loaded){dlclose(loaded);return major;}}return 0;}
static void kio_remember_accessory(void *object,bool value){void (*remember)(void *,bool)=kio_helper(kio_major(),"porthole_kio_accessory");if(remember)remember(object,value);}
void kio_custom_widget(void *object,void *widget) __asm__("_ZN11KFileWidget15setCustomWidgetEP7QWidget");
void kio_custom_widget(void *object,void *widget){void (*original)(void *,void *)=dlsym(RTLD_NEXT,"_ZN11KFileWidget15setCustomWidgetEP7QWidget");kio_remember_accessory(object,widget!=NULL);if(original)original(object,widget);}
void kio_custom_labeled(void *object,const void *label,void *widget) __asm__("_ZN11KFileWidget15setCustomWidgetERK7QStringP7QWidget");
void kio_custom_labeled(void *object,const void *label,void *widget){void (*original)(void *,const void *,void *)=dlsym(RTLD_NEXT,"_ZN11KFileWidget15setCustomWidgetERK7QStringP7QWidget");kio_remember_accessory(object,widget!=NULL);if(original)original(object,label,widget);}
void kio_accept(void *object) __asm__("_ZN11KFileWidget6acceptEv");
void kio_accept(void *object){bool (*adapter)(void *)=kio_helper(kio_major(),"porthole_kio_accept");if(adapter&&adapter(object))return;void (*original)(void *)=dlsym(RTLD_NEXT,"_ZN11KFileWidget6acceptEv");if(original)original(object);}
static void *kio_result(void *result,void *object,int kind,const char *name){bool (*adapter)(void *,void *,int)=kio_helper(kio_major(),"porthole_kio_result");if(adapter&&adapter(result,object,kind))return result;void (*original)(void *,void *)=dlsym(RTLD_NEXT,name);if(original)original(result,object);return result;}
#define KIO_RESULT(function,mangled,kind) void *function(void *result,void *object) __asm__(mangled);void *function(void *result,void *object){return kio_result(result,object,kind,mangled);}
KIO_RESULT(kio_selected_urls,"_ZNK11KFileWidget12selectedUrlsEv",0)
KIO_RESULT(kio_selected_url,"_ZNK11KFileWidget11selectedUrlEv",1)
KIO_RESULT(kio_selected_files,"_ZNK11KFileWidget13selectedFilesEv",2)
KIO_RESULT(kio_selected_file,"_ZNK11KFileWidget12selectedFileEv",3)

static void qt_file_selection_setter(void *object,const void *value,const char *name){
    QtSymbol symbol={name,NULL,0};resolve_qt(&symbol);if(!symbol.original)return;
    void (*reset)(void *)=symbol.major==4?helper(4,"porthole_qt4_reset_result"):NULL;if(reset)reset(object);
    ((void (*)(void *,const void *))symbol.original)(object,value);
}
#define FILE_SETTER(function,mangled) void function(void *object,const void *value) __asm__(mangled);void function(void *object,const void *value){qt_file_selection_setter(object,value,mangled);}
FILE_SETTER(qt_select_file,"_ZN11QFileDialog10selectFileERK7QString")
FILE_SETTER(qt_set_directory,"_ZN11QFileDialog12setDirectoryERK7QString")
FILE_SETTER(qt_set_directory_object,"_ZN11QFileDialog12setDirectoryERK4QDir")
FILE_SETTER(qt_select_filter,"_ZN11QFileDialog16selectNameFilterERK7QString")
