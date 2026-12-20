#pragma once

// 从 ZIP 压缩包里提取所有 PNG 图片到 destDir。
// 文件名由本函数生成（不使用压缩包内的路径/文件名，避免路径穿越）。
// 返回成功导出的图片数量；出错返回 -1。
int STWatermarkZipExtract(const char *zipPath, const char *destDir);
