/* Test the public loader callback contract with synthetic link maps. */
#include <assert.h>
#include "../../../../base/file-dialog-connectors/gtk-symbol-audit.c"
int main(void){
 struct link_map own={0},gtk={0},glass={0},foreign={0};
 gtk.l_name="/lib/libgtk-3.so.0";glass.l_name="/lib/libglassgtk3.so";foreign.l_name="/lib/libunrelated.so";
 bridge=&own;bindings[0].address=12345;
 Elf64_Sym symbol={0};symbol.st_value=99;
 uintptr_t caller=(uintptr_t)&glass,provider=(uintptr_t)&gtk;unsigned int flags=0;
 assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_dialog_run")==12345);
 flags=LA_SYMB_DLSYM;assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_dialog_run")==12345);
 flags=LA_SYMB_ALTVALUE;assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_dialog_run")==99);
 flags=0;assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_init")==99);
 caller=(uintptr_t)&foreign;assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_dialog_run")==99);
 caller=(uintptr_t)&glass;provider=(uintptr_t)&foreign;assert(la_symbind64(&symbol,0,&caller,&provider,&flags,"gtk_dialog_run")==99);
 uintptr_t closing=(uintptr_t)&own;la_objclose(&closing);assert(!bridge&&!bindings[0].address);
 return 0;
}
