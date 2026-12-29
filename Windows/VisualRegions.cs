using System.Drawing;
using System.Drawing.Imaging;

namespace Tietu;

sealed record VisualRegion(Rectangle Bounds, string Title);

/// <summary>纯视觉分栏与卡片轮廓检测：直接分析屏幕冻帧位图，无需任何辅助功能权限即可识别顶部栏、多栏布局和独立卡片。</summary>
static class VisualRegionDetector
{
    readonly record struct HRun(int Y, int X0, int X1, int Strength);

    public static unsafe List<VisualRegion> Detect(Bitmap snapshot, Point snapshotOrigin, Rectangle targetBounds, float scale)
    {
        var screenRect = new Rectangle(snapshotOrigin, snapshot.Size);
        var visible = Rectangle.Intersect(targetBounds, screenRect);
        scale = Math.Max(1f, scale);
        float minLogW = 240f * scale;
        float minLogH = 160f * scale;
        if (visible.Width < minLogW || visible.Height < minLogH) return [];

        int originPxX = Math.Max(0, visible.X - snapshotOrigin.X);
        int originPxY = Math.Max(0, visible.Y - snapshotOrigin.Y);
        int pxW = Math.Min(snapshot.Width - originPxX, visible.Width);
        int pxH = Math.Min(snapshot.Height - originPxY, visible.Height);
        if (pxW < 64 || pxH < 64) return [];

        float ptW = pxW / scale;
        float ptH = pxH / scale;
        float targetCellPt = Math.Max(2f, Math.Max(ptW, ptH) / 720f);
        int stepPx = Math.Max(1, (int)MathF.Round(targetCellPt * scale));
        int gw = pxW / stepPx;
        int gh = pxH / stepPx;
        float cellPt = stepPx / scale;
        if (gw < 30 || gh < 25) return [];

        var luma = new byte[gw * gh];
        var edgeH = new byte[gw * gh];
        var edgeV = new byte[gw * gh];

        var lockRect = new Rectangle(originPxX, originPxY, pxW, pxH);
        var data = snapshot.LockBits(lockRect, ImageLockMode.ReadOnly, PixelFormat.Format32bppArgb);
        try
        {
            byte* basePtr = (byte*)data.Scan0;
            int stride = data.Stride;

            static int PixelLuma(byte* ptr, int stride, int x, int y)
            {
                byte* p = ptr + y * stride + x * 4;
                return (p[2] * 77 + p[1] * 150 + p[0] * 29) >> 8;
            }

            for (int gy = 0; gy < gh; gy++)
            {
                int py0 = gy * stepPx;
                int pyMid = py0 + stepPx / 2;
                for (int gx = 0; gx < gw; gx++)
                {
                    int px0 = gx * stepPx;
                    int pxMid = px0 + stepPx / 2;
                    int lMid = PixelLuma(basePtr, stride, pxMid, pyMid);

                    int maxEH = 0;
                    int prevY = lMid;
                    for (int dy = 0; dy < stepPx; dy++)
                    {
                        int l = PixelLuma(basePtr, stride, pxMid, py0 + dy);
                        if (dy > 0)
                        {
                            int d = Math.Abs(l - prevY);
                            if (d > maxEH) maxEH = d;
                        }
                        prevY = l;
                    }

                    int maxEV = 0;
                    int prevX = lMid;
                    for (int dx = 0; dx < stepPx; dx++)
                    {
                        int l = PixelLuma(basePtr, stride, px0 + dx, pyMid);
                        if (dx > 0)
                        {
                            int d = Math.Abs(l - prevX);
                            if (d > maxEV) maxEV = d;
                        }
                        prevX = l;
                    }

                    int idx = gy * gw + gx;
                    luma[idx] = (byte)lMid;
                    edgeH[idx] = (byte)Math.Min(255, maxEH);
                    edgeV[idx] = (byte)Math.Min(255, maxEV);
                }
            }
        }
        finally
        {
            snapshot.UnlockBits(data);
        }

        for (int gy = 1; gy < gh; gy++)
        {
            int row = gy * gw;
            int prev = (gy - 1) * gw;
            for (int gx = 1; gx < gw; gx++)
            {
                int dH = Math.Abs(luma[row + gx] - luma[prev + gx]);
                if (dH > edgeH[row + gx]) edgeH[row + gx] = (byte)dH;
                int dV = Math.Abs(luma[row + gx] - luma[row + gx - 1]);
                if (dV > edgeV[row + gx]) edgeV[row + gx] = (byte)dV;
            }
        }

        Rectangle ToScreenRect(int x0, int y0, int x1, int y1)
        {
            int left = visible.X + x0 * stepPx;
            int top = visible.Y + y0 * stepPx;
            int right = Math.Min(visible.Right, visible.X + x1 * stepPx);
            int bottom = Math.Min(visible.Bottom, visible.Y + y1 * stepPx);
            var r = Rectangle.FromLTRB(left, top, right, bottom);
            r.Intersect(targetBounds);
            return r;
        }

        // 外扩安全留白，保证边缘和圆角绝不被裁掉像素
        Rectangle ExpandSafeRect(int x0, int y0, int x1, int y1, int px0, int py0, int px1, int py1)
        {
            int pad = Math.Max(4, (int)MathF.Ceiling(4.5f * scale));
            var pane = ToScreenRect(px0, py0, px1, py1);
            var r = ToScreenRect(x0, y0, x1, y1);
            int left = Math.Max(pane.Left, r.Left - pad);
            int top = Math.Max(pane.Top, r.Top - pad);
            int right = Math.Min(pane.Right, r.Right + pad);
            int bottom = Math.Min(pane.Bottom, r.Bottom + pad);
            var expanded = Rectangle.FromLTRB(left, top, Math.Max(left + 1, right), Math.Max(top + 1, bottom));
            expanded.Intersect(targetBounds);
            return expanded;
        }

        // 1. 递归 XY-Cut 分割顶部栏与多栏布局
        var panes = new List<(int x0, int y0, int x1, int y1)>();
        int minPaneW = Math.Max(12, (int)MathF.Round(110f / cellPt));
        int minPaneH = Math.Max(8, (int)MathF.Round(36f / cellPt));

        double VerticalDividerScore(int x, int y0, int y1)
        {
            if (y1 - y0 < minPaneH) return 0;
            int edgeHits = 0, smoothHits = 0, validCount = 0;
            int prevL = luma[y0 * gw + x];
            for (int y = y0 + 2; y < y1 - 2; y++)
            {
                int idx = y * gw + x;
                int e = Math.Max(edgeV[idx], Math.Max(edgeV[idx - 1], edgeV[idx + 1]));
                if (e >= 6) edgeHits++;
                int l = luma[idx];
                if (Math.Abs(l - prevL) <= 10) smoothHits++;
                prevL = l;
                validCount++;
            }
            if (validCount <= 10) return 0;
            double er = (double)edgeHits / validCount;
            double sr = (double)smoothHits / validCount;
            return (er >= 0.93 && sr >= 0.86) ? (er + sr) : 0;
        }

        double HorizontalDividerScore(int y, int x0, int x1)
        {
            if (x1 - x0 < minPaneW) return 0;
            int edgeHits = 0, smoothHits = 0, validCount = 0;
            int prevL = luma[y * gw + x0];
            for (int x = x0 + 2; x < x1 - 2; x++)
            {
                int idx = y * gw + x;
                int e = Math.Max(edgeH[idx], Math.Max(edgeH[(y - 1) * gw + x], edgeH[(y + 1) * gw + x]));
                if (e >= 6) edgeHits++;
                int l = luma[idx];
                if (Math.Abs(l - prevL) <= 10) smoothHits++;
                prevL = l;
                validCount++;
            }
            if (validCount <= 10) return 0;
            double er = (double)edgeHits / validCount;
            double sr = (double)smoothHits / validCount;
            return (er >= 0.93 && sr >= 0.86) ? (er + sr) : 0;
        }

        void SplitPane(int x0, int y0, int x1, int y1, int depth)
        {
            if (depth >= 3 || (x1 - x0) < minPaneW || (y1 - y0) < minPaneH)
            {
                panes.Add((x0, y0, x1, y1));
                return;
            }
            int bestXPos = -1;
            double bestXScore = 0;
            if (x1 - x0 >= minPaneW * 2)
            {
                for (int x = x0 + minPaneW; x <= x1 - minPaneW; x++)
                {
                    double s = VerticalDividerScore(x, y0, y1);
                    if (s > bestXScore) { bestXScore = s; bestXPos = x; }
                }
            }
            int bestYPos = -1;
            double bestYScore = 0;
            if (y1 - y0 >= minPaneH * 2)
            {
                for (int y = y0 + minPaneH; y <= y1 - minPaneH; y++)
                {
                    double s = HorizontalDividerScore(y, x0, x1);
                    if (s > bestYScore) { bestYScore = s; bestYPos = y; }
                }
            }
            if (bestXPos >= 0 && (bestYPos < 0 || bestXScore >= bestYScore))
            {
                SplitPane(x0, y0, bestXPos, y1, depth + 1);
                SplitPane(bestXPos, y0, x1, y1, depth + 1);
                return;
            }
            if (bestYPos >= 0)
            {
                SplitPane(x0, y0, x1, bestYPos, depth + 1);
                SplitPane(x0, bestYPos, x1, y1, depth + 1);
                return;
            }
            panes.Add((x0, y0, x1, y1));
        }
        SplitPane(2, 2, gw - 2, gh - 2, 0);

        // 2. 在各分栏内匹配四边连续的独立卡片与图片框（就近吸附圆角并校验外侧背景一致性）
        int minCardW = Math.Max(20, (int)MathF.Round(100f / cellPt));
        int minCardH = Math.Max(8, (int)MathF.Round(32f / cellPt));
        int baseCornerSkip = Math.Max(2, (int)MathF.Round(6f / cellPt));
        int maxCornerSearch = Math.Max(3, (int)MathF.Round(11f / cellPt));
        int maxGap = Math.Max(2, (int)MathF.Round(4f / cellPt));
        var cardRects = new List<Rectangle>();

        foreach (var (px0, py0, px1, py1) in panes)
        {
            int pw = px1 - px0;
            int ph = py1 - py0;
            if (pw < minCardW || ph < minCardH) continue;

            var hRuns = new List<HRun>();
            for (int y = py0 + 2; y < py1 - 2; y++)
            {
                int runStart = -1;
                int strength = 0;
                for (int x = px0 + 1; x < px1 - 1; x++)
                {
                    int idx = y * gw + x;
                    int e = Math.Max(edgeH[idx], Math.Max(edgeH[(y - 1) * gw + x], edgeH[(y + 1) * gw + x]));
                    bool sOn = Math.Abs(luma[idx] - luma[idx - 1]) <= 10;
                    bool sAbove = Math.Abs(luma[(y - 1) * gw + x] - luma[(y - 1) * gw + x - 1]) <= 8;
                    bool sBelow = Math.Abs(luma[(y + 1) * gw + x] - luma[(y + 1) * gw + x - 1]) <= 8;
                    if (e >= 6 && (sOn || sAbove || sBelow))
                    {
                        if (runStart < 0) { runStart = x; strength = 0; }
                        strength += edgeH[idx];
                    }
                    else if (runStart >= 0)
                    {
                        if (x - runStart >= minCardW / 2)
                            hRuns.Add(new HRun(y, runStart, x, strength));
                        runStart = -1;
                    }
                }
                if (runStart >= 0 && (px1 - 1) - runStart >= minCardW / 2)
                    hRuns.Add(new HRun(y, runStart, px1 - 1, strength));
            }

            var filteredH = new List<HRun>();
            foreach (var r in hRuns)
            {
                if (filteredH.Count > 0)
                {
                    var last = filteredH[^1];
                    if (Math.Abs(last.Y - r.Y) <= 2 && Math.Abs(last.X0 - r.X0) <= 6 && Math.Abs(last.X1 - r.X1) <= 6)
                    {
                        if (r.Strength > last.Strength)
                            filteredH[^1] = r;
                        continue;
                    }
                }
                filteredH.Add(r);
            }

            (double Cov, int ExactX) VEdgeContinuousCoverage(int x, int y0, int y1, int skip)
            {
                int ys = y0 + skip;
                int ye = y1 - skip;
                if (ye <= ys + 2) return (0, x);
                int hits = 0, curGap = 0, hits0 = 0, hitsM = 0, hitsP = 0;
                for (int y = ys; y < ye; y++)
                {
                    int c0 = (x >= 1 && x < gw - 1) ? edgeV[y * gw + x] : 0;
                    int cm = (x - 1 >= 1) ? edgeV[y * gw + x - 1] : 0;
                    int cp = (x + 1 < gw - 1) ? edgeV[y * gw + x + 1] : 0;
                    if (c0 >= 6 || cm >= 6 || cp >= 6)
                    {
                        hits++;
                        curGap = 0;
                        if (c0 >= cm && c0 >= cp) hits0++;
                        else if (cm >= cp) hitsM++;
                        else hitsP++;
                    }
                    else
                    {
                        curGap++;
                        if (curGap > maxGap) return (0, x);
                    }
                }
                int exactX = (hitsM > hits0 && hitsM >= hitsP) ? (x - 1) : ((hitsP > hits0 && hitsP > hitsM) ? (x + 1) : x);
                return ((double)hits / (ye - ys), exactX);
            }

            (bool Clean, int AvgLuma) HOutsideStats(int y, int dir, int x0, int x1, int skip)
            {
                int oy = y + dir * 2;
                if (oy < 1 || oy >= gh - 1 || x1 - x0 <= skip * 2 + 4) return (true, -1);
                int dirty = 0, sum = 0, total = 0;
                for (int x = x0 + skip; x < x1 - skip; x++)
                {
                    total++;
                    int l = luma[oy * gw + x];
                    sum += l;
                    if (Math.Abs(l - luma[oy * gw + x - 1]) > 8 || edgeV[oy * gw + x] >= 8)
                        dirty++;
                }
                return total > 0 ? ((double)dirty / total <= 0.18, sum / total) : (true, -1);
            }

            double HCoverage(int y, int x0, int x1, int skip)
            {
                int xs = x0 + skip;
                int xe = x1 - skip;
                if (xe <= xs + 2) return 0;
                int hits = 0;
                for (int x = xs; x < xe; x++)
                {
                    int e = Math.Max(edgeH[y * gw + x], Math.Max(edgeH[(y - 1) * gw + x], edgeH[(y + 1) * gw + x]));
                    if (e >= 6) hits++;
                }
                return (double)hits / (xe - xs);
            }

            for (int i = 0; i < filteredH.Count; i++)
            {
                var top = filteredH[i];
                (Rectangle Rect, int BotY, bool Clean, bool LumaMatch)? firstMatch = null;
                (Rectangle Rect, int BotY, bool Clean, bool LumaMatch)? outerMatch = null;

                for (int j = i + 1; j < filteredH.Count; j++)
                {
                    var bot = filteredH[j];
                    int ch = bot.Y - top.Y;
                    if (ch < minCardH) continue;
                    if (ch > (int)(ph * 0.94)) break;
                    bool leftAligned = Math.Abs(top.X0 - bot.X0) <= 6;
                    bool rightAligned = Math.Abs(top.X1 - bot.X1) <= 6;
                    if (!leftAligned && !rightAligned) continue;
                    if (Math.Abs(top.X0 - bot.X0) > 24 || Math.Abs(top.X1 - bot.X1) > 24) continue;

                    int lx = Math.Min(top.X0, bot.X0);
                    int rx = Math.Max(top.X1, bot.X1);
                    if (rx - lx < minCardW) continue;

                    int skip = Math.Min(maxCornerSearch, Math.Max(baseCornerSkip, ch / 7));

                    double bestLC = 0;
                    int bestLX = lx;
                    for (int d = 0; d <= skip; d++)
                    {
                        int[] cands = d == 0 ? [lx] : (d <= 2 ? [lx - d, lx + d] : [lx - d]);
                        foreach (int cx in cands)
                        {
                            if (cx < px0 || cx >= px1 - 1) continue;
                            var res = VEdgeContinuousCoverage(cx, top.Y, bot.Y, skip);
                            if (res.Cov >= 0.86)
                            {
                                bestLC = res.Cov;
                                bestLX = res.ExactX;
                                break;
                            }
                            if (res.Cov > bestLC)
                            {
                                bestLC = res.Cov;
                                bestLX = res.ExactX;
                            }
                        }
                        if (bestLC >= 0.86) break;
                    }
                    if (bestLC < 0.80) continue;

                    double bestRC = 0;
                    int bestRX = rx;
                    for (int d = 0; d <= skip; d++)
                    {
                        int[] cands = d == 0 ? [rx] : (d <= 2 ? [rx + d, rx - d] : [rx + d]);
                        foreach (int cx in cands)
                        {
                            if (cx <= px0 + 1 || cx > px1) continue;
                            var res = VEdgeContinuousCoverage(cx, top.Y, bot.Y, skip);
                            if (res.Cov >= 0.86)
                            {
                                bestRC = res.Cov;
                                bestRX = res.ExactX;
                                break;
                            }
                            if (res.Cov > bestRC)
                            {
                                bestRC = res.Cov;
                                bestRX = res.ExactX;
                            }
                        }
                        if (bestRC >= 0.86) break;
                    }
                    if (bestRC < 0.80 || bestRX - bestLX < minCardW) continue;

                    double topCov = HCoverage(top.Y, bestLX, bestRX, skip);
                    double botCov = HCoverage(bot.Y, bestLX, bestRX, skip);
                    var topOut = HOutsideStats(top.Y, -1, bestLX, bestRX, skip);
                    var botOut = HOutsideStats(bot.Y, 1, bestLX, bestRX, skip);
                    bool lumaMatch = topOut.AvgLuma < 0 || botOut.AvgLuma < 0 || Math.Abs(topOut.AvgLuma - botOut.AvgLuma) <= 22;
                    bool standardEdges = topCov >= 0.65 && botCov >= 0.65 && Math.Max(topCov, botCov) >= 0.82;
                    bool brightTopPhoto = topCov >= 0.35 && botCov >= 0.80 && bestLC >= 0.85 && bestRC >= 0.85 && topOut.Clean && botOut.Clean && lumaMatch;
                    if (!standardEdges && !brightTopPhoto) continue;

                    var rect = ExpandSafeRect(bestLX, top.Y, bestRX, bot.Y, px0, py0, px1, py1);
                    if (rect.Width <= 0 || rect.Height <= 0) continue;

                    var entry = (rect, bot.Y, botOut.Clean, lumaMatch);
                    if (firstMatch == null)
                        firstMatch = entry;
                    else
                        outerMatch = entry;
                }

                if (firstMatch is { } first)
                {
                    if (outerMatch is { } outer && (!first.Clean || !first.LumaMatch) && outer.Clean && outer.LumaMatch)
                    {
                        cardRects.Add(outer.Rect);
                    }
                    else
                    {
                        cardRects.Add(first.Rect);
                        if (outerMatch is { } outer2 && outer2.BotY - first.BotY >= minCardH)
                            cardRects.Add(outer2.Rect);
                    }
                }
            }
        }

        // 3. 去重并按面积从小到大排序
        var results = new List<VisualRegion>();
        foreach (var rect in cardRects)
        {
            if (!results.Any(r => IoU(r.Bounds, rect) > 0.72f))
                results.Add(new VisualRegion(rect, "页面卡片"));
        }

        double wholeArea = (double)visible.Width * visible.Height;
        foreach (var (x0, y0, x1, y1) in panes)
        {
            var rect = ToScreenRect(x0, y0, x1, y1);
            if (rect.Width < 90f * scale || rect.Height < 32f * scale) continue;
            if ((double)rect.Width * rect.Height < wholeArea * 0.92)
            {
                bool isTopBar = rect.Height <= 84f * scale && (rect.Y - visible.Y) <= 14f * scale && rect.Width >= visible.Width * 0.25f;
                string label = isTopBar ? "顶部栏" : "页面分栏";
                if (!results.Any(r => IoU(r.Bounds, rect) > 0.88f))
                    results.Add(new VisualRegion(rect, label));
            }
        }

        results.Sort((a, b) => ((long)a.Bounds.Width * a.Bounds.Height).CompareTo((long)b.Bounds.Width * b.Bounds.Height));
        return results.Count > 44 ? results.GetRange(0, 44) : results;
    }

    static float IoU(Rectangle a, Rectangle b)
    {
        var inter = Rectangle.Intersect(a, b);
        if (inter.Width <= 0 || inter.Height <= 0) return 0;
        long ia = (long)inter.Width * inter.Height;
        long ua = (long)a.Width * a.Height + (long)b.Width * b.Height - ia;
        return ua > 0 ? (float)ia / ua : 0;
    }
}
