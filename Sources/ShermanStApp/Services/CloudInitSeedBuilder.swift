import Foundation
import ShermanStCore

struct CloudInitSeedConfig: Equatable, Sendable {
    let vmID: String
    let hostname: String
    let osFamily: AgentVMOSFamily
    let variant: AgentVMInstallVariant
    let username: String
    let password: String

    init(
        vmID: String,
        hostname: String,
        osFamily: AgentVMOSFamily,
        variant: AgentVMInstallVariant,
        username: String = "sherman",
        password: String = "sherman"
    ) {
        self.vmID = vmID
        self.hostname = AgentVMManifest.sanitizeSlug(from: hostname, fallback: "sherman-vm")
        self.osFamily = osFamily
        self.variant = variant
        self.username = username
        self.password = password
    }
}

/// Generates `NoCloud` `cloud-init` seed files (`meta-data`, `user-data`, `network-config`)
/// and packages them into `seed-cidata.iso` natively via `/usr/bin/hdiutil makehybrid`.
enum CloudInitSeedBuilder {
    static let seedISOFileName = "seed-cidata.iso"

    static func renderMetaData(config: CloudInitSeedConfig) -> String {
        """
        instance-id: \(config.vmID)
        local-hostname: \(config.hostname)
        """
    }

    static func renderNetworkConfig() -> String {
        """
        version: 2
        ethernets:
          all-en:
            match:
              name: "en*"
            dhcp4: true
          all-eth:
            match:
              name: "eth*"
            dhcp4: true
        """
    }

    static func renderUserData(config: CloudInitSeedConfig) -> String {
        let agentBase64 = Data(LinuxGuestAgentScript.scriptSource.utf8).base64EncodedString()
        let guiInstallBlock = guiProvisioningSnippet(osFamily: config.osFamily, variant: config.variant, username: config.username)
        let shellLine = config.osFamily == .alpine ? "/bin/sh" : "/bin/bash"

        return """
        #cloud-config
        hostname: \(config.hostname)
        manage_etc_hosts: true
        users:
          - name: \(config.username)
            gecos: Sherman Agent User
            groups: sudo, wheel
            shell: \(shellLine)
            lock_passwd: false
            sudo: ALL=(ALL) NOPASSWD:ALL
        ssh_pwauth: true
        chpasswd:
          list: |
            \(config.username):\(config.password)
          expire: false
        growpart:
          mode: auto
          devices: ["/"]
          ignore_growroot_disabled: false
        resize_rootfs: true
        write_files:
          - path: /usr/local/bin/shermanst-guest-agent.py
            encoding: b64
            permissions: '0755'
            content: \(agentBase64)
          - path: /etc/systemd/system/shermanst-guest-agent.service
            permissions: '0644'
            content: |
              [Unit]
              Description=Sherman St Linux Guest Agent (AF_VSOCK)
              After=network.target

              [Service]
              Type=simple
              ExecStartPre=-/bin/sh -c 'if [ -f /mnt/shermanst-shared/shermanst-guest-agent.py ] && ! cmp -s /mnt/shermanst-shared/shermanst-guest-agent.py /usr/local/bin/shermanst-guest-agent.py; then cp /mnt/shermanst-shared/shermanst-guest-agent.py /usr/local/bin/shermanst-guest-agent.py && chmod 0755 /usr/local/bin/shermanst-guest-agent.py; fi'
              ExecStart=/usr/bin/env python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port \(AgentVMVsockFrameCodec.defaultPort)
              Restart=always
              RestartSec=2

              [Install]
              WantedBy=multi-user.target
          - path: /etc/init.d/shermanst-guest-agent
            permissions: '0755'
            content: |
              #!/sbin/openrc-run
              command="/usr/bin/env"
              command_args="python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port \(AgentVMVsockFrameCodec.defaultPort)"
              command_background="yes"
              pidfile="/run/shermanst-guest-agent.pid"
              depend() {
                  need localmount
              }
        runcmd:
          - mkdir -p /mnt/shermanst-shared /mnt/shermanst-project
          - mount -t virtiofs shermanst-shared /mnt/shermanst-shared || true
          - mount -t virtiofs shermanst-project-shared /mnt/shermanst-project || true
          - |
            if ! grep -q "shermanst-shared" /etc/fstab 2>/dev/null; then
              echo "shermanst-shared /mnt/shermanst-shared virtiofs rw,nofail 0 0" >> /etc/fstab
              echo "shermanst-project-shared /mnt/shermanst-project virtiofs rw,nofail 0 0" >> /etc/fstab
            fi
          - |
            if ! command -v python3 >/dev/null 2>&1; then
              if command -v apt-get >/dev/null 2>&1; then
                apt-get update && apt-get install -y python3
              elif command -v dnf >/dev/null 2>&1; then
                dnf install -y python3
              elif command -v apk >/dev/null 2>&1; then
                apk add --no-cache python3
              fi
            fi
          - |
            if command -v systemctl >/dev/null 2>&1; then
              systemctl daemon-reload
              systemctl enable --now shermanst-guest-agent.service
            elif command -v rc-update >/dev/null 2>&1; then
              rc-update add shermanst-guest-agent default || true
              rc-service shermanst-guest-agent start || true
            else
              nohup python3 /usr/local/bin/shermanst-guest-agent.py --cid 2 --port \(AgentVMVsockFrameCodec.defaultPort) >/var/log/shermanst-guest-agent.log 2>&1 &
            fi
        \(guiInstallBlock)
        """
    }

    private static func guiProvisioningSnippet(
        osFamily: AgentVMOSFamily,
        variant: AgentVMInstallVariant,
        username: String
    ) -> String {
        guard variant == .desktopGUI else {
            return "  - echo \"Sherman St Minimal CLI cloud-init ready\""
        }
        switch osFamily {
        case .debian, .ubuntu:
            return """
              - |
                export DEBIAN_FRONTEND=noninteractive
                apt-get update && apt-get install -y --no-install-recommends xorg xfce4 xfce4-terminal lightdm lightdm-gtk-greeter dbus-x11 xdotool scrot xclip xdg-utils imagemagick || true
                apt-get install -y --no-install-recommends firefox-esr || apt-get install -y --no-install-recommends chromium || true
                mkdir -p /etc/lightdm/lightdm.conf.d /etc/X11
                printf "/usr/sbin/lightdm\\n" > /etc/X11/default-display-manager
                printf "[Seat:*]\\nautologin-user=\(username)\\nautologin-user-timeout=0\\nautologin-session=xfce\\n" > /etc/lightdm/lightdm.conf.d/50-shermanst-autologin.conf
                systemctl set-default graphical.target || true
                systemctl enable --now lightdm || true
            """
        case .fedora:
            return """
              - |
                dnf clean all && dnf makecache --refresh || true
                dnf install -y --setopt=install_weak_deps=False xorg-x11-server-Xorg xorg-x11-xinit xfce4-session xfwm4 xfce4-panel xfdesktop xfce4-terminal lightdm lightdm-gtk xdotool scrot xclip xdg-utils ImageMagick || true
                mkdir -p /etc/lightdm/lightdm.conf.d
                printf "[Seat:*]\\nautologin-user=\(username)\\nautologin-user-timeout=0\\nautologin-session=xfce\\n" > /etc/lightdm/lightdm.conf.d/50-shermanst-autologin.conf
                systemctl set-default graphical.target || true
                systemctl enable --now lightdm || true
            """
        case .alpine:
            return """
              - |
                apk add --no-cache xfce4 xfce4-terminal lightdm-gtk-greeter xorg-server xf86-video-fbdev dbus xdotool scrot xclip xdg-utils imagemagick firefox || true
                rc-update add dbus default || true
                rc-update add lightdm default || true
                rc-service dbus start || true
                rc-service lightdm start || true
            """
        case .macOS, .customLinux:
            return "  - echo \"Custom desktop GUI step skipped\""
        }
    }

    static func buildSeedISO(
        config: CloudInitSeedConfig,
        seedDirectoryURL: URL,
        outputISOURL: URL
    ) throws {
        let fm = FileManager.default
        if fm.fileExists(atPath: seedDirectoryURL.path) {
            try fm.removeItem(at: seedDirectoryURL)
        }
        try fm.createDirectory(
            at: seedDirectoryURL,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )

        try renderMetaData(config: config).write(
            to: seedDirectoryURL.appendingPathComponent("meta-data"),
            atomically: true,
            encoding: .utf8
        )
        try renderUserData(config: config).write(
            to: seedDirectoryURL.appendingPathComponent("user-data"),
            atomically: true,
            encoding: .utf8
        )
        try renderNetworkConfig().write(
            to: seedDirectoryURL.appendingPathComponent("network-config"),
            atomically: true,
            encoding: .utf8
        )

        if fm.fileExists(atPath: outputISOURL.path) {
            try fm.removeItem(at: outputISOURL)
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/hdiutil")
        process.arguments = [
            "makehybrid",
            "-iso",
            "-joliet",
            "-default-volume-name", "cidata",
            "-o", outputISOURL.path,
            seedDirectoryURL.path
        ]
        let stderrPipe = Pipe()
        process.standardOutput = Pipe()
        process.standardError = stderrPipe
        try process.run()
        process.waitUntilExit()

        guard process.terminationStatus == 0, fm.fileExists(atPath: outputISOURL.path) else {
            let errText = String(
                data: stderrPipe.fileHandleForReading.readDataToEndOfFile(),
                encoding: .utf8
            ) ?? "hdiutil failed"
            throw NSError(
                domain: "ShermanSt.CloudInit",
                code: Int(process.terminationStatus),
                userInfo: [NSLocalizedDescriptionKey: "Failed to create cloud-init ISO: \(errText)"]
            )
        }
    }
}
