/* GNU's public rtld-audit API covers JNI/FLTK's explicit GTK dlsym handles.
 * Only known toolkit callers and the listed dialog symbols are redirected.
 * dlsym itself, RTLD_NEXT semantics, other callers and other APIs stay intact. */
#ifndef _GNU_SOURCE
#define _GNU_SOURCE
#endif
#include <link.h>
#include <stdint.h>
#include <string.h>
#include <elf.h>
#ifdef PORTHOLE_AUDIT_DEBUG
#include <unistd.h>
static void trace(const char *value){write(2,value,strlen(value));write(2,"\n",1);}
#endif

struct Binding {const char *name;uintptr_t address;};
static struct Binding bindings[]={
 {"gtk_dialog_run",0},{"gtk_widget_show",0},{"gtk_widget_show_all",0},
 {"gtk_window_present",0},{"gtk_widget_set_visible",0},{"gtk_widget_hide",0},
 {"gtk_widget_destroy",0},{"gtk_window_destroy",0},
 {"gtk_file_chooser_get_filename",0},{"gtk_file_chooser_get_filenames",0},
 {"gtk_file_chooser_get_uri",0},{"gtk_file_chooser_get_uris",0},
 {"gtk_file_chooser_get_file",0},{"gtk_file_chooser_get_files",0},
 {"gtk_file_chooser_set_current_name",0},{"gtk_file_chooser_set_current_folder",0},{"gtk_file_chooser_set_current_folder_file",0},
 {"gtk_file_chooser_set_current_folder_uri",0},
 {"gtk_file_filter_add_pattern",0},{"gtk_file_filter_add_mime_type",0},
 {"gtk_file_chooser_add_choice",0},{"gtk_file_chooser_remove_choice",0},
 {"gtk_file_selection_get_filename",0},{"gtk_file_selection_get_selections",0}
};
static struct link_map *bridge, *ui_bridge;
static uintptr_t ui_dialog_run;
static const char *basename_of(const char *path){const char *slash=strrchr(path?path:"",'/');return slash?slash+1:(path?path:"");}
static uintptr_t dynamic_pointer(struct link_map *map,ElfW(Addr) value){return value<map->l_addr?map->l_addr+value:value;}
static void discover_bridge(struct link_map *map, int native_ui) {
    const ElfW(Sym) *symbols=0;const char *strings=0;const uint32_t *hash=0,*gnu=0;size_t count=0;
    for(const ElfW(Dyn) *entry=map->l_ld;entry->d_tag!=DT_NULL;entry++) {
        if(entry->d_tag==DT_SYMTAB)symbols=(void *)dynamic_pointer(map,entry->d_un.d_ptr);
        else if(entry->d_tag==DT_STRTAB)strings=(void *)dynamic_pointer(map,entry->d_un.d_ptr);
        else if(entry->d_tag==DT_HASH)hash=(void *)dynamic_pointer(map,entry->d_un.d_ptr);
        else if(entry->d_tag==DT_GNU_HASH)gnu=(void *)dynamic_pointer(map,entry->d_un.d_ptr);
    }
    if(!symbols||!strings)return;
    if(hash)count=hash[1];
    else if(gnu) {
        const uint32_t *buckets=(const uint32_t *)((const ElfW(Addr) *)(gnu+4)+gnu[2]);
        const uint32_t *chains=buckets+gnu[0];uint32_t last=gnu[1];
        for(uint32_t i=0;i<gnu[0];i++)if(buckets[i]>last)last=buckets[i];
        if(last>=gnu[1]&&last<1000000){while(!(chains[last-gnu[1]]&1)&&last<1000000)last++;count=last+1;}
    }
    if(count>1000000)return;
    for(size_t i=0;i<count;i++)if(symbols[i].st_shndx!=SHN_UNDEF && ELF64_ST_TYPE(symbols[i].st_info)==STT_FUNC) {
        const char *name=strings+symbols[i].st_name;
        uintptr_t address=map->l_addr+symbols[i].st_value;
        if(native_ui) {
            if(strcmp(name,"gtk_dialog_run")==0)ui_dialog_run=address;
        } else {
            for(size_t j=0;j<sizeof(bindings)/sizeof(bindings[0]);j++)
                if(strcmp(name,bindings[j].name)==0)bindings[j].address=address;
        }
    }
    if(native_ui)ui_bridge=map;else bridge=map;
#ifdef PORTHOLE_AUDIT_DEBUG
    trace(bindings[0].address?"AUDIT bridge ready":"AUDIT bridge missing");
#endif
}
unsigned int la_version(unsigned int version){return version>=LAV_CURRENT?LAV_CURRENT:0;}
unsigned int la_objopen(struct link_map *map,Lmid_t namespace_id,uintptr_t *cookie) {
    *cookie=(uintptr_t)map;
    if(namespace_id==LM_ID_BASE) {
        const char *name=basename_of(map->l_name);
        if(strcmp(name,"porthole-gtk-ui.so")==0)discover_bridge(map,1);
        if(strcmp(name,"porthole-file-dialogs.so")==0)discover_bridge(map,0);
    }
    return LA_FLG_BINDTO|LA_FLG_BINDFROM;
}
unsigned int la_objclose(uintptr_t *cookie) {
    if((struct link_map *)*cookie==ui_bridge){ui_bridge=0;ui_dialog_run=0;}
    if((struct link_map *)*cookie==bridge){bridge=0;for(size_t i=0;i<sizeof(bindings)/sizeof(bindings[0]);i++)bindings[i].address=0;}
    return 0;
}
uintptr_t la_symbind64(Elf64_Sym *symbol,unsigned int index,uintptr_t *reference,uintptr_t *definition,unsigned int *flags,const char *name) {
    (void)index;
#ifdef PORTHOLE_AUDIT_DEBUG
    if(strncmp(name,"gtk_",4)==0) {trace(name);trace(((struct link_map *)*reference)->l_name);trace((*flags&LA_SYMB_ALTVALUE)?"ALTVALUE":"ORIGINAL");}
#endif
    if(!bridge || (*flags&LA_SYMB_ALTVALUE))return symbol->st_value;
    const struct link_map *ref=(void *)*reference,*def=(void *)*definition;
    if(!ref||!def)return symbol->st_value;
    const char *caller=basename_of(ref->l_name),*provider=basename_of(def->l_name);
    if(strncmp(provider,"libgtk-",7)!=0)return symbol->st_value;
    if(strncmp(caller,"libglass",8)!=0 && strncmp(caller,"libswt-pi",9)!=0 && strncmp(caller,"libfltk",7)!=0)return symbol->st_value;
    if(ui_dialog_run&&strcmp(name,"gtk_dialog_run")==0)return ui_dialog_run;
    for(size_t i=0;i<sizeof(bindings)/sizeof(bindings[0]);i++)if(bindings[i].address&&strcmp(name,bindings[i].name)==0)return bindings[i].address;
    return symbol->st_value;
}
