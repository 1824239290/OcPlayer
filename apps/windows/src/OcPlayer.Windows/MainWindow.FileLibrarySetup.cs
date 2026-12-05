using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using OcPlayer.CoreAdapter;
using OcPlayer.Windows.Services;
using static OcPlayer.Windows.Controls.DemoUi;

namespace OcPlayer.Windows;

public sealed partial class MainWindow
{
    private async Task ShowAddFileLibrary(FileLibrarySource? source = null, FileLibraryDefinition? target = null, bool remote = false, bool connectionOnly = false)
    {
        var files = App.EnsureCore().FileLibrary; await files.Setup();
        using var lifetime = new CancellationTokenSource(); var token = lifetime.Token;
        var draft = Guid.NewGuid().ToString("N"); var accessRef = source?.AccessRef ?? source?.SourceId ?? Guid.NewGuid().ToString("N");
        FileLibraryValidation? validation = null; string? revision = null; var expires = DateTimeOffset.MinValue;
        FileLibraryAccess? access = null; FileLibraryRemoteDirectory? directory = null;
        FileLibraryCreation? created = null; var addedRoots = new HashSet<string>(StringComparer.Ordinal);
        var folders = new List<string>(); var busy = false;
        var body = Stack(14); var status = Muted(""); var selectedFolders = Stack(7); var remoteFolders = Stack(7);
        var form = new ContentControl { Content = body, HorizontalContentAlignment = HorizontalAlignment.Stretch };
        var kindOptions = source is not null ? new[] { source.Kind } : remote ? files.Capabilities!.SourceKinds.Where(x => x != "localFolder").ToArray() : new[] { "localFolder" };
        var kind = new ComboBox { Header = "来源类型", ItemsSource = kindOptions.Select(FileLibraryService.SourceLabel).ToArray(), SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch, IsEnabled = source is null && kindOptions.Length > 1 };
        string Kind() => kindOptions[Math.Max(0, kind.SelectedIndex)];
        var sourceName = new TextBox { Header = "来源名称", Text = source?.DisplayName ?? (remote ? "远程媒体库" : "本地媒体库"), IsEnabled = source is null && remote };
        var name = new TextBox { Header = "分类名称", Text = target?.Name ?? "电影", IsEnabled = target is null };
        var type = new ComboBox { Header = "分类类型", ItemsSource = new[] { "电影", "电视剧" }, SelectedIndex = target?.Type == "tvshows" ? 1 : 0, IsEnabled = target is null, HorizontalAlignment = HorizontalAlignment.Stretch };
        var address = new TextBox { Header = "远程根地址", Text = source?.RootPath ?? "", PlaceholderText = "https://nas/dav/ 或 smb://nas/共享名/", IsEnabled = source is null };
        var auth = new ComboBox { Header = "认证方式", ItemsSource = new[] { "用户名和密码", "Bearer Token", "无需认证 / SMB 访客" }, SelectedIndex = 0, HorizontalAlignment = HorizontalAlignment.Stretch };
        var username = new TextBox { Header = "用户名" }; var password = new PasswordBox { Header = "密码" }; var bearer = new PasswordBox { Header = "Bearer Token" };
        var domain = new TextBox { Header = "SMB 域（可选）" }; var signing = new CheckBox { Content = "要求 SMB 连接签名", IsChecked = true }; var encryption = new CheckBox { Content = "要求 SMB3 加密", IsChecked = false };
        var remoteForm = Stack(10); foreach (var field in new UIElement[] { address, auth, username, password, bearer, domain, signing, encryption }) remoteForm.Children.Add(field);
        object Credential() => Kind() == "smb"
            ? new FileLibrarySmbCredential(auth.SelectedIndex == 2 ? "guest" : "password", username.Text, password.Password, domain.Text, signing.IsChecked == true, encryption.IsChecked == true)
            : new FileLibraryWebDavCredential(auth.SelectedIndex switch { 1 => "bearer", 2 => "none", _ => "basic" }, username.Text, password.Password, bearer.Password);
        if (source?.Kind == "webdav" && files.WebDavCredential(source) is { } dav)
        { auth.SelectedIndex = dav.Type switch { "bearer" => 1, "none" => 2, _ => 0 }; username.Text = dav.Username ?? ""; password.Password = dav.Password ?? ""; bearer.Password = dav.Token ?? ""; }
        if (source?.Kind == "smb" && files.SmbCredential(source) is { } smb)
        { auth.SelectedIndex = smb.Type == "guest" ? 2 : 0; username.Text = smb.Username ?? ""; password.Password = smb.Password ?? ""; domain.Text = smb.Domain ?? ""; signing.IsChecked = smb.RequireSigning ?? true; encryption.IsChecked = smb.RequireEncryption ?? false; }
        var dialog = new ContentDialog { XamlRoot = Root.XamlRoot, Title = connectionOnly ? "更新远程连接" : target is null ? "添加文件媒体库分类" : "添加文件夹到「" + target.Name + "」",
            PrimaryButtonText = connectionOnly ? "保存连接" : "添加并扫描", CloseButtonText = "取消", DefaultButton = ContentDialogButton.Primary, IsPrimaryButtonEnabled = false };
        void Update()
        {
            var isRemote = Kind() != "localFolder";
            remoteForm.Visibility = isRemote ? Visibility.Visible : Visibility.Collapsed;
            username.Visibility = password.Visibility = auth.SelectedIndex == 0 ? Visibility.Visible : Visibility.Collapsed;
            bearer.Visibility = Kind() == "webdav" && auth.SelectedIndex == 1 ? Visibility.Visible : Visibility.Collapsed;
            domain.Visibility = signing.Visibility = encryption.Visibility = Kind() == "smb" && auth.SelectedIndex != 2 ? Visibility.Visible : Visibility.Collapsed;
            if (Kind() == "smb" && auth.SelectedIndex == 1) auth.SelectedIndex = 0;
            dialog.IsPrimaryButtonEnabled = !busy && (connectionOnly ? access is not null
                : folders.Count > 0 && name.Text.Trim().Length > 0 && (target is not null || validation is not null && expires > DateTimeOffset.UtcNow)
                    && (!isRemote || access is not null && (source is not null || sourceName.Text.Trim().Length > 0)));
        }
        void ResetRemote() { access = null; directory = null; folders.Clear(); remoteFolders.Children.Clear(); RenderFolders(); Update(); }
        void RenderFolders()
        {
            selectedFolders.Children.Clear();
            foreach (var folder in folders.ToArray())
            {
                var row = Stack(4); row.Children.Add(Muted(folder));
                row.Children.Add(Button("移除", () => { folders.Remove(folder); RenderFolders(); Update(); })); selectedFolders.Children.Add(row);
            }
        }
        async Task Run(Func<Task> work)
        {
            if (busy) return; busy = true; form.IsEnabled = false; status.Text = "正在处理…"; Update();
            try { await work(); if (!token.IsCancellationRequested) status.Text = ""; }
            catch (OperationCanceledException) { }
            catch (Exception ex) { status.Text = ex.Message; }
            finally { busy = false; form.IsEnabled = true; Update(); }
        }
        Button Action(string label, Func<Task> work) => Button(label, async () => await Run(work));
        async Task Browse(string path)
        {
            if (access is null) return;
            directory = Kind() == "smb" ? await files.Sdk.BrowseSmbAsync(access.AccessId, path, token) : await files.Sdk.BrowseWebDavAsync(access.AccessId, path, token);
            remoteFolders.Children.Clear(); remoteFolders.Children.Add(Muted(directory.RootPath));
            if (directory.RelativePath.Length > 0)
            {
                var parent = directory.RelativePath.TrimEnd('/'); var slash = parent.LastIndexOf('/'); parent = slash < 0 ? "" : parent[..slash];
                remoteFolders.Children.Add(Action("上一级", () => Browse(parent)));
            }
            var selected = directory;
            remoteFolders.Children.Add(Button("将此目录加入分类", () => { if (!folders.Contains(selected.RootPath)) folders.Add(selected.RootPath); RenderFolders(); Update(); }));
            foreach (var entry in directory.Entries.Where(x => x.IsDirectory)) remoteFolders.Children.Add(Action("📁 " + entry.RelativePath.TrimEnd('/').Split('/').Last(), () => Browse(entry.RelativePath)));
        }
        body.Children.Add(kind); body.Children.Add(sourceName);
        if (!connectionOnly && target is null)
        {
            body.Children.Add(Muted("1. 验证已保存的 TMDB 凭据，再选择分类文件夹。凭据与镜像可在 TMDB 设置中修改。"));
            var verified = Muted("");
            body.Children.Add(Action("验证 TMDB", async () =>
            {
                validation = null; validation = await files.Validate(draft, token); revision = FileLibraryService.Revision(App.Core!.Tmdb.Settings.Current);
                expires = DateTimeOffset.UtcNow.AddSeconds(validation.ExpiresInSeconds); verified.Text = "TMDB 验证成功";
            })); body.Children.Add(verified);
        }
        body.Children.Add(remoteForm);
        remoteForm.Children.Add(Action("验证连接并浏览目录", async () =>
        {
            ResetRemote(); var credential = Credential();
            access = credential is FileLibrarySmbCredential smb ? await files.Sdk.PrepareSmbAsync(address.Text.Trim(), smb, accessRef, token)
                : await files.Sdk.PrepareWebDavAsync(address.Text.Trim(), (FileLibraryWebDavCredential)credential, accessRef, token);
            if (!connectionOnly) await Browse("");
        }));
        if (!connectionOnly)
        {
            body.Children.Add(remoteFolders); body.Children.Add(name); body.Children.Add(type);
            var localButton = Action("选择本地文件夹…", async () =>
            {
                var picker = new global::Windows.Storage.Pickers.FolderPicker(); picker.FileTypeFilter.Add("*");
                WinRT.Interop.InitializeWithWindow.Initialize(picker, WinRT.Interop.WindowNative.GetWindowHandle(this));
                var folder = await picker.PickSingleFolderAsync(); token.ThrowIfCancellationRequested();
                if (folder is not null && !folders.Contains(folder.Path, StringComparer.OrdinalIgnoreCase)) folders.Add(folder.Path);
                RenderFolders();
            });
            localButton.Visibility = Kind() == "localFolder" ? Visibility.Visible : Visibility.Collapsed; body.Children.Add(localButton);
            body.Children.Add(selectedFolders); body.Children.Add(Muted("可多次添加不同磁盘的文件夹，合并在同一分类中。电影和电视剧请分别创建分类。目录之间不能重复或互相包含。"));
        }
        body.Children.Add(status); body.Children.Add(Muted("This product uses the TMDB API but is not endorsed or certified by TMDB."));
        kind.SelectionChanged += (_, _) => { ResetRemote(); Update(); };
        auth.SelectionChanged += (_, _) => { ResetRemote(); Update(); };
        address.TextChanged += (_, _) => ResetRemote(); username.TextChanged += (_, _) => ResetRemote(); domain.TextChanged += (_, _) => ResetRemote();
        password.PasswordChanged += (_, _) => ResetRemote(); bearer.PasswordChanged += (_, _) => ResetRemote();
        signing.Checked += (_, _) => ResetRemote(); signing.Unchecked += (_, _) => ResetRemote(); encryption.Checked += (_, _) => ResetRemote(); encryption.Unchecked += (_, _) => ResetRemote();
        name.TextChanged += (_, _) => Update();
        sourceName.TextChanged += (_, _) => Update();
        dialog.Content = new ScrollViewer { Content = form, MaxHeight = Math.Max(240, Root.XamlRoot.Size.Height - 230), MinWidth = 420, HorizontalScrollBarVisibility = ScrollBarVisibility.Disabled };
        dialog.Closing += (_, args) => { if (busy) args.Cancel = true; };
        string? resultingSource = null;
        dialog.PrimaryButtonClick += async (_, args) =>
        {
            args.Cancel = true; var deferral = args.GetDeferral();
            try
            {
                await Run(async () =>
                {
                    if (connectionOnly) { await files.UpdateConnection(source!, Credential(), token); args.Cancel = false; return; }
                    var settings = App.Core!.Tmdb.Settings.Current;
                    if (target is null && (validation is null || revision != FileLibraryService.Revision(settings) || expires <= DateTimeOffset.UtcNow))
                        throw new InvalidOperationException("TMDB 验证已过期或配置已更改，请重新验证。");
                    var saveExistingCredential = Kind() != "localFolder" && (source is not null || created is not null);
                    foreach (var folder in folders.ToArray())
                    {
                        if (addedRoots.Contains(folder)) continue;
                        var receipt = Kind() == "localFolder" ? await files.Sdk.PrepareAccessAsync(folder, cancellation: token) : access!;
                        if (created is null && target is null)
                        {
                            var input = new FileLibraryCreate(draft, validation!.VerificationId, revision!, settings.ApiBase, receipt.AccessId,
                                sourceName.Text.Trim(), Kind() == "localFolder" ? receipt.RootPath : folder, name.Text.Trim(), type.SelectedIndex == 1 ? "tvshows" : "movies", source?.SourceId, Kind());
                            created = source is null && Kind() != "localFolder"
                                ? await files.CreateRemoteSource(input, accessRef, Credential(), token)
                                : await files.Create(input, token);
                            // Freeze the committed identity when later folders fail; retries only add remaining roots.
                            name.IsEnabled = type.IsEnabled = kind.IsEnabled = false;
                        }
                        else await files.Sdk.AddRootAsync(target?.SourceId ?? created!.Library.SourceId, target?.LibraryId ?? created!.Library.LibraryId,
                            receipt.AccessId, Kind() == "localFolder" ? receipt.RootPath : folder, Kind(), token);
                        addedRoots.Add(folder);
                        if (saveExistingCredential)
                        {
                            files.SaveCredential(accessRef, Credential());
                            saveExistingCredential = false;
                        }
                    }
                    if (saveExistingCredential) files.SaveCredential(accessRef, Credential());
                    resultingSource = target?.SourceId ?? created?.Library.SourceId; args.Cancel = false; files.NotifyChanged();
                });
            }
            finally { deferral.Complete(); }
        };
        Update();
        try { await ShowDialogAsync(dialog); }
        finally { lifetime.Cancel(); password.Password = ""; bearer.Password = ""; }
        if (resultingSource is not null && !_closing) await ActivateFileSource(resultingSource);
    }
}
