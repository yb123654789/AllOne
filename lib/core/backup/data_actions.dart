
import 'package:archive/archive_io.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../storage/app_paths.dart';
import '../storage/storage_providers.dart';
import '../storage/vault.dart';
import 'backup_service.dart';
import 'sync_service.dart';

Future<String?> askPassword(BuildContext context,String title,{bool create=false}) async {
  var value='',repeat='';
  return showDialog<String>(context:context,barrierDismissible:false,builder:(ctx)=>
    StatefulBuilder(builder:(ctx,rebuild)=>AlertDialog(
      title:Text(title),
      content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,children:[
        if(create) const Text('至少 10 个字符。忘记口令无法恢复。原有备份、外链、地图、文件名及临时预览不受此口令保护。'),
        TextField(autofocus:true,obscureText:true,enableSuggestions:false,autocorrect:false,
          decoration:const InputDecoration(labelText:'口令'),onChanged:(s)=>rebuild(()=>value=s)),
        if(create) TextField(obscureText:true,enableSuggestions:false,autocorrect:false,
          decoration:const InputDecoration(labelText:'再次输入'),onChanged:(s)=>rebuild(()=>repeat=s)),
      ])),
      actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('取消')),
        FilledButton(onPressed:value.length>=10 && (!create || value==repeat)?
          ()=>Navigator.pop(ctx,value):null,child:const Text('确定')),
      ],
    )));
}

Future<bool> confirmData(BuildContext context,String title,String message) async =>
    await showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
      title:Text(title),content:Text(message),actions:[
        TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('取消')),
        FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('继续')),
      ]))??false;

Future<bool> confirmPlain(BuildContext context)=>confirmData(context,'导出明文',
    '导出文件不受口令保护，接收者可以直接阅读。请妥善保存。');

Future<void> runDataAction(BuildContext context,WidgetRef ref,
    Future<bool> Function() action) async {
  final navigator=Navigator.of(context,rootNavigator:true);
  final messenger=ScaffoldMessenger.of(context);
  final dialog=showDialog<void>(context:context,barrierDismissible:false,
    builder:(_)=>const PopScope(canPop:false,child:AlertDialog(
      content:Row(children:[CircularProgressIndicator(),SizedBox(width:20),
        Expanded(child:Text('正在处理，请保持应用开启…'))]))));
  var refresh=false;
  var message='操作完成';
  try {
    refresh=await action();
  } catch(e) {
    debugPrint('AllOne data action: ${e.runtimeType}');
    message=e is FormatException ? e.message : '未能完成，请核对口令、可用空间和文件权限后重试';
  } finally {
    if(navigator.mounted) navigator.pop();
    await dialog;
  }
  if(!context.mounted) return;
  if(refresh){
    PaintingBinding.instance.imageCache.clear();
    ref.invalidate(jsonStoreProvider);
  }
  messenger.showSnackBar(SnackBar(content:Text(message)));
}

Future<void> exportData(BuildContext context,WidgetRef ref) async {
  if(Vault.current==null && !await confirmPlain(context)) return;
  if(!context.mounted) return;
  await runDataAction(context,ref,() async {
    final file=await BackupService.exportBackup();
    await Share.shareXFiles([XFile(file)],text:'AllOne 数据备份');
    return false;
  });
}

Future<void> restoreData(BuildContext context,WidgetRef ref) async {
  final picked=await FilePicker.platform.pickFiles(type:FileType.custom,allowedExtensions:['zip']);
  final path=picked?.files.single.path;
  if(path==null || !context.mounted) return;
  bool encrypted;
  try {
    final input=InputFileStream(path);
    try {
      encrypted=ZipDecoder().decodeBuffer(input).any((f)=>f.name==Vault.marker);
    } finally {await input.close();}
  } catch(_){
    if(context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content:Text('备份无法读取')));
    return;
  }
  if(!context.mounted) return;
  final pass=encrypted?await askPassword(context,'输入备份口令'):null;
  if(encrypted && pass==null) return;
  if(!context.mounted || !await confirmData(context,'合并恢复',
      '备份中的同名记录将替换本机版本，未包含的文件保留。需要足够的临时空间。'
      '${encrypted && Vault.current==null ? '当前本地未加密，恢复后将以明文保存。':''}')) return;
  if(!context.mounted) return;
  await runDataAction(context,ref,() async {
    await BackupService.restoreFromZip(path,password:pass);
    return true;
  });
}

class VaultTile extends ConsumerWidget {
  const VaultTile({super.key});
  @override
  Widget build(BuildContext context,WidgetRef ref) {
    ref.watch(jsonStoreProvider);
    final active=Vault.current!=null;
    return ListTile(leading:Icon(active?Icons.lock:Icons.lock_open),
      title:Text(active?'关闭本地加密':'启用本地加密'),
      subtitle:Text(active?'启动时需口令，备份继承加密':'保护记录、草稿和内嵌附件。转换需额外磁盘空间。'),
      onTap:()async{
        final password=await askPassword(context,active?'验证后解密全部数据':'设置加密口令',create:!active);
        if(password==null || !context.mounted)return;
        await runDataAction(context,ref,()async{
          final dir=await AppPaths.dataRoot();
          if(active) await Vault.unlock(dir,password);
          final next=active?null:await Vault.derive(password,Vault.random(16));
          await Vault.convertTree(dir,next);
          return true;
        });
      });
  }
}

class SyncTile extends ConsumerWidget {
  const SyncTile({super.key});
  @override
  Widget build(BuildContext context,WidgetRef ref){
    ref.watch(jsonStoreProvider);
    final key=Vault.current;
    if(key==null)return const ListTile(leading:Icon(Icons.sync_disabled),
      title:Text('双端同步'),subtitle:Text('如需在两台设备间交换同步包，请先在两端启用加密。'));
    final service=SyncService(Vault.home!,key);
    return ExpansionTile(leading:const Icon(Icons.sync),title:const Text('双端同步'),
      subtitle:const Text('离线交换加密包。合并后再发回另一端。仅同步八个模块，不含草稿和设备偏好。'),
      children:[
        ListTile(title:const Text('发送加密同步包'),onTap:()=>runDataAction(context,ref,()async{
          final path=await service.export();
          await Share.shareXFiles([XFile(path)],text:'AllOne 加密同步包');
          return false;
        })),
        ListTile(title:const Text('合并另一台设备的同步包'),onTap:()async{
          final file=await FilePicker.platform.pickFiles(type:FileType.custom,allowedExtensions:['zip']);
          final path=file?.files.single.path;
          if(path==null||!context.mounted)return;
          final pass=await askPassword(context,'输入发送端口令');
          if(pass==null||!context.mounted||!await confirmData(context,'合并数据',
              '包括对方已删除的记录。同一文件两边都改过时需选择版本，记账以账户月为单位。覆盖前保留本机恢复点，请保留原同步包。'))return;
          if(!context.mounted)return;
          await runDataAction(context,ref,()async{
            await service.import(path,pass,(name,deleted,other)async{
              if(!context.mounted)return null;
              return showDialog<bool>(context:context,builder:(ctx)=>AlertDialog(
                title:const Text('两端修改冲突'),content:Text('$name\n本机${deleted?"已删除":"有修改"}，对方${other?"已删除":"有修改"}。'),
                actions:[
                  TextButton(onPressed:()=>Navigator.pop(ctx),child:const Text('取消合并')),
                  TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('保留本机')),
                  FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('采用对方')),
                ]));
            });
            return true;
          });
        })
      ]);
  }
}
