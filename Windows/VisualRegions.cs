using System.Drawing;
using System.Drawing.Imaging;

namespace Tietu;

sealed record VisualRegion(Rectangle Bounds, string Title);

/// <summary>纯视觉分栏与卡片轮廓检测：直接分析屏幕冻帧位图，无需任何辅助功能权限即可识别顶部栏、多栏布局和独立卡片。</summary>
static class VisualRegionDetector
{
    readonly record struct HRun(int Y, int X0, int X1);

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
            return (er >= 0.82 && sr >= 0.84) ? (er + sr) : 0;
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
            return (er >= 0.82 && sr >= 0.84) ? (er + sr) : 0;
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

        // 2. 在各分栏内匹配四边连续的独立卡片轮廓
        int minCardW = Math.Max(20, (int)MathF.Round(115f / cellPt));
        int minCardH = Math.Max(8, (int)MathF.Round(32f / cellPt));
        int baseCornerSkip = Math.Max(2, (int)MathF.Round(8f / cellPt));
        int maxCornerSkip = Math.Max(3, (int)MathF.Round(18f / cellPt));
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
                for (int x = px0 + 1; x < px1 - 1; x++)
                {
                    int idx = y * gw + x;
                    int e = Math.Max(edgeH[idx], Math.Max(edgeH[(y - 1) * gw + x], edgeH[(y + 1) * gw + x]));
                    bool sOn = Math.Abs(luma[idx] - luma[idx - 1]) <= 10;
                    bool sAbove = Math.Abs(luma[(y - 1) * gw + x] - luma[(y - 1) * gw + x - 1]) <= 8;
                    bool sBelow = Math.Abs(luma[(y + 1) * gw + x] - luma[(y + 1) * gw + x - 1]) <= 8;
                    if (e >= 6 && (sOn || sAbove || sBelow))
                    {
                        if (runStart < 0) runStart = x;
                    }
                    else if (runStart >= 0)
                    {
                        if (x - runStart >= minCardW - maxCornerSkip * 2)
                            hRuns.Add(new HRun(y, runStart, x));
                        runStart = -1;
                    }
                }
                if (runStart >= 0 && (px1 - 1) - runStart >= minCardW - maxCornerSkip * 2)
                    hRuns.Add(new HRun(y, runStart, px1 - 1));
            }

            var filteredH = new List<HRun>();
            foreach (var r in hRuns)
            {
                if (filteredH.Count > 0)
                {
                    var last = filteredH[^1];
                    if (Math.Abs(last.Y - r.Y) <= 2 && Math.Abs(last.X0 - r.X0) <= 6 && Math.Abs(last.X1 - r.X1) <= 6)
                        continue;
                }
                filteredH.Add(r);
            }

            double VEdgeContinuousCoverage(int x, int y0, int y1, int skip)
            {
                int ys = y0 + skip;
                int ye = y1 - skip;
                if (ye <= ys + 2) return 0;
                int hits = 0, curGap = 0;
                for (int y = ys; y < ye; y++)
                {
                    bool hit = false;
                    for (int dx = -2; dx <= 2; dx++)
                    {
                        int xx = x + dx;
                        if (xx >= 1 && xx < gw - 1 && edgeV[y * gw + xx] >= 6)
                        {
                            hit = true;
                            break;
                        }
                    }
                    if (hit)
                    {
                        hits++;
                        curGap = 0;
                    }
                    else
                    {
                        curGap++;
                        if (curGap > maxGap) return 0;
                    }
                }
                return (double)hits / (ye - ys);
            }

            for (int i = 0; i < filteredH.Count; i++)
            {
                var top = filteredH[i];
                HRun? matchedInner = null;
                HRun? matchedOuter = null;
                for (int j = i + 1; j < filteredH.Count; j++)
                {
                    var bot = filteredH[j];
                    int ch = bot.Y - top.Y;
                    if (ch < minCardH) continue;
                    if (ch > (int)(ph * 0.94)) break;
                    if (Math.Abs(top.X0 - bot.X0) > 10 || Math.Abs(top.X1 - bot.X1) > 10) continue;

                    int skip = Math.Min(maxCornerSkip, Math.Max(baseCornerSkip, ch / 6));
                    int lx = Math.Min(top.X0, bot.X0);
                    int rx = Math.Max(top.X1, bot.X1);

                    double bestLC = 0;
                    int bestLX = lx;
                    for (int candX = Math.Max(px0, lx - skip); candX <= Math.Min(px1 - 1, lx + 2); candX++)
                    {
                        double c = VEdgeContinuousCoverage(candX, top.Y, bot.Y, skip);
                        if (c > bestLC) { bestLC = c; bestLX = candX; }
                    }
                    if (bestLC < 0.80) continue;

                    double bestRC = 0;
                    int bestRX = rx;
                    for (int candX = Math.Max(px0 + 1, rx - 2); candX <= Math.Min(px1, rx + skip); candX++)
                    {
                        double c = VEdgeContinuousCoverage(candX, top.Y, bot.Y, skip);
                        if (c > bestRC) { bestRC = c; bestRX = candX; }
                    }
                    if (bestRC < 0.80 || bestRX - bestLX < minCardW) continue;

                    if (matchedInner == null)
                    {
                        matchedInner = new HRun(bot.Y, bestLX, bestRX);
                        var rect = ToScreenRect(bestLX, top.Y, bestRX, bot.Y);
                        if (rect.Width > 0 && rect.Height > 0) cardRects.Add(rect);
                    }
                    else
                    {
                        matchedOuter = new HRun(bot.Y, bestLX, bestRX);
                    }
                }
                if (matchedOuter is { } outer && matchedInner is { } inner && outer.Y - inner.Y >= minCardH)
                {
                    var rect = ToScreenRect(outer.X0, top.Y, outer.X1, outer.Y);
                    if (rect.Width > 0 && rect.Height > 0) cardRects.Add(rect);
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
