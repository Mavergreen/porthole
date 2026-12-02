#include <gtk/gtk.h>
#include <stdio.h>
static void clicked(GtkWidget *button,gpointer data){(void)button;(*(int *)data)++;}
int main(int argc,char **argv){
 gtk_init(&argc,&argv);GtkWidget *parent=gtk_window_new(GTK_WINDOW_TOPLEVEL);gtk_widget_show(parent);
 const char *modes[]={"save","multiple","directory","cancel"};
 for(int i=0;i<4;i++){
  char title[80];snprintf(title,sizeof title,"Porthole probe: %s",modes[i]);GtkWidget *dialog=gtk_file_selection_new(title);gtk_window_set_transient_for(GTK_WINDOW(dialog),GTK_WINDOW(parent));
  /* Legacy GtkFileSelection has no action enum: use the explicit Porthole hint,
     never infer intent from a translated title. Without a hint, Open is default. */
  if(i==0||i==2)g_object_set_data(G_OBJECT(dialog),"porthole-file-selection-action",i==0?"save":"directory");
  gtk_file_selection_set_select_multiple(GTK_FILE_SELECTION(dialog),i==1);
  int clicks=0;g_signal_connect(i==3?GTK_FILE_SELECTION(dialog)->cancel_button:GTK_FILE_SELECTION(dialog)->ok_button,"clicked",G_CALLBACK(clicked),&clicks);
  int response=gtk_dialog_run(GTK_DIALOG(dialog));
  if(i==3){if(response!=GTK_RESPONSE_CANCEL||clicks!=1)return 1;}
  else{
   if(response!=GTK_RESPONSE_OK||clicks!=1)return 2;gchar **files=gtk_file_selection_get_selections(GTK_FILE_SELECTION(dialog));int count=g_strv_length(files);if(count!=(i==1?2:1))return 3;
   for(int j=0;j<count;j++)if(!g_str_has_prefix(files[j],"/Mac/"))return 4;
   if(i==0&&!g_file_set_contents(files[0],"synthetic legacy GTK2 save\n",-1,NULL))return 5;
   if(i==2&&!g_file_test(files[0],G_FILE_TEST_IS_DIR))return 6;
   g_strfreev(files);
  }
  gtk_widget_destroy(dialog);
 }
 gtk_widget_destroy(parent);puts("PASS legacy GtkFileSelection results, button callbacks, explicit Save/directory and cancellation");return 0;
}
