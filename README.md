# Easy Record

随心撸

想怎么撸就怎么撸

## 依赖

### 构建依赖

- `zig` 0.17
- `libpipewire-0.3`
- `libsystemd`（`sd-bus`）

### 运行时依赖

- `pipewire` 与 `xdg-desktop-portal`（及对应合成器后端，如 `xdg-desktop-portal-wlr`）
- `ffmpeg`（需支持 `libx264`）
- `slurp`（交互选区；指定 `-g` 时可不用）
- `wofi`（仅 `--tray` 模式右键菜单需要，托盘本身需 `StatusNotifierWatcher` 如 `waybar`）

## 构建

zig 0.17

```sh
zig build
```

## 安装

```sh
zig build install-user -Doptimize=ReleaseFast -Ddest=<不包含任何环境变量的绝对路径>
```

## 使用

```sh
easy-record [--tray] [-g \"X,Y WxH\"] [-d DIR] [-t SECONDS] [-o FILE.mp4]; Ctrl-C stops 
```
