#include <gtk/gtk.h>
#include <stdio.h>
#include <string.h>
int main(int argc,char **argv){
 gtk_init(&argc,&argv);GtkWidget *parent=gtk_window_new(GTK_WINDOW_TOPLEVEL);gtk_widget_show(parent);
 const char *modes[]={"save","multiple","directory","cancel"};
 for(int i=0;i<4;i++){
  char title[80];snprintf(title,sizeof title,"Porthole probe: %s",modes[i]);
  GtkWidget *dialog=gtk_file_chooser_dialog_new(title,GTK_WINDOW(parent),i==0?GTK_FILE_CHOOSER_ACTION_SAVE:i==2?GTK_FILE_CHOOSER_ACTION_SELECT_FOLDER:GTK_FILE_CHOOSER_ACTION_OPEN,"Cancel",GTK_RESPONSE_CANCEL,"Choose",GTK_RESPONSE_ACCEPT,NULL);
  gtk_file_chooser_set_current_folder(GTK_FILE_CHOOSER(dialog),g_getenv("PORTHOLE_CHOOSER_FIXTURE"));
  gtk_file_chooser_set_select_multiple(GTK_FILE_CHOOSER(dialog),i==1);
  GtkFileFilter *filter=gtk_file_filter_new();gtk_file_filter_set_name(filter,"Text");gtk_file_filter_add_pattern(filter,"*.txt");gtk_file_chooser_add_filter(GTK_FILE_CHOOSER(dialog),filter);
  if(i==0)gtk_file_chooser_set_current_name(GTK_FILE_CHOOSER(dialog),"draft.pdf");
  int response=gtk_dialog_run(GTK_DIALOG(dialog));
  if(i==3){if(response!=GTK_RESPONSE_CANCEL)return 1;}
  else{
   if(response!=GTK_RESPONSE_ACCEPT)return 2;GSList *files=gtk_file_chooser_get_filenames(GTK_FILE_CHOOSER(dialog));
   if(g_slist_length(files)!=(i==1?2:1))return 3;
   for(GSList *p=files;p;p=p->next)if(!g_str_has_prefix(p->data,"/Mac/"))return 4;
   if(i==0&&!g_file_set_contents(files->data,"synthetic GTK2 save\n",-1,NULL))return 5;
   if(i==2&&!g_file_test(files->data,G_FILE_TEST_IS_DIR))return 6;
   g_slist_free_full(files,g_free);
  }
  gtk_widget_destroy(dialog);
 }
 gtk_widget_destroy(parent);puts("PASS GTK2 Save/multiple/directory/cancel contracts");return 0;
}
