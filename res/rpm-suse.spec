Name:       cc-remote
Version:    1.1.9
Release:    0
Summary:    RPM package
License:    GPL-3.0
Requires:   gtk3 libxcb1 libXfixes3 alsa-utils libXtst6 libva2 gstreamer-plugins-base gstreamer-plugin-pipewire
Recommends: libayatana-appindicator3-1 xdotool

# https://docs.fedoraproject.org/en-US/packaging-guidelines/Scriptlets/

%description
The best open-source remote desktop client software, written in Rust.

%prep
# we have no source, so nothing here

%build
# we have no source, so nothing here

%global __python %{__python3}

%install
mkdir -p %{buildroot}/usr/bin/
mkdir -p %{buildroot}/usr/share/cc-remote/
mkdir -p %{buildroot}/usr/share/cc-remote/files/
mkdir -p %{buildroot}/usr/share/icons/hicolor/256x256/apps/
mkdir -p %{buildroot}/usr/share/icons/hicolor/scalable/apps/
install -m 755 $HBB/target/release/rustdesk %{buildroot}/usr/bin/cc-remote
install $HBB/libsciter-gtk.so %{buildroot}/usr/share/cc-remote/libsciter-gtk.so
install $HBB/res/rustdesk.service %{buildroot}/usr/share/cc-remote/files/
install $HBB/res/linux-icon.png %{buildroot}/usr/share/icons/hicolor/256x256/apps/cc-remote.png
install $HBB/res/scalable.svg %{buildroot}/usr/share/icons/hicolor/scalable/apps/cc-remote.svg
install $HBB/res/rustdesk.desktop %{buildroot}/usr/share/cc-remote/files/
install $HBB/res/rustdesk-link.desktop %{buildroot}/usr/share/cc-remote/files/

%files
/usr/bin/cc-remote
/usr/share/cc-remote/libsciter-gtk.so
/usr/share/cc-remote/files/rustdesk.service
/usr/share/icons/hicolor/256x256/apps/cc-remote.png
/usr/share/icons/hicolor/scalable/apps/cc-remote.svg
/usr/share/cc-remote/files/rustdesk.desktop
/usr/share/cc-remote/files/rustdesk-link.desktop

%changelog
# let's skip this for now

%pre
# can do something for centos7
case "$1" in
  1)
    # for install
  ;;
  2)
    # for upgrade
    systemctl stop cc-remote || true
  ;;
esac

%post
cp /usr/share/cc-remote/files/rustdesk.service /etc/systemd/system/cc-remote.service
cp /usr/share/cc-remote/files/rustdesk.desktop /usr/share/applications/cc-remote.desktop
cp /usr/share/cc-remote/files/rustdesk-link.desktop /usr/share/applications/cc-remote-link.desktop
systemctl daemon-reload
systemctl enable cc-remote
systemctl start cc-remote
update-desktop-database

%preun
case "$1" in
  0)
    # for uninstall
    systemctl stop cc-remote || true
    systemctl disable cc-remote || true
    rm /etc/systemd/system/cc-remote.service || true
  ;;
  1)
    # for upgrade
  ;;
esac

%postun
case "$1" in
  0)
    # for uninstall
    rm /usr/share/applications/cc-remote.desktop || true
    rm /usr/share/applications/cc-remote-link.desktop || true
    update-desktop-database
  ;;
  1)
    # for upgrade
  ;;
esac
