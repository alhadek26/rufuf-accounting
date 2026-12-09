# حسابات مؤسسة رفوف الإنشاء للمقاولات

نظام محاسبي يعمل مباشرة على Supabase وواجهة ويب ثابتة جاهزة للرفع على GitHub والنشر عبر GitHub Pages أو Vercel.

## محتويات المشروع
- `index.html`: الواجهة الكاملة مطابقة للتصميم الأصلي.
- `config.js`: إعدادات الاتصال بمشروع Supabase (Publishable Key فقط).
- `supabase/schema.sql`: هيكل الجداول، قواعد الحماية (RLS)، ودوال الحفظ الذرية.
- `vercel.json`: إعداد استضافة الملفات الثابتة على Vercel.

## طريقة الرفع على GitHub والتشغيل
1. أنشئ مستودعاً (Repository) جديداً على GitHub (يفضّل أن يكون **Private** أو **Public** حسب رغبتك)، وارفع ملفات هذا المجلد إليه:
   ```bash
   git init
   git add .
   git commit -m "Initial commit: Rufuf accounting system"
   git branch -M main
   git remote add origin https://github.com/<USERNAME>/<REPO>.git
   git push -u origin main
   ```
2. **للنشر على GitHub Pages**:
   - من داخل المستودع على GitHub افتح **Settings → Pages**.
   - في **Source** اختر **Deploy from a branch** ثم الفرع `main` والمجلد `/ (root)` واضغط **Save**.
3. **أو للنشر على Vercel**:
   - اربط مستودع GitHub من لوحة Vercel واضغط **Deploy** مباشرة بدون خطوات بناء إضافية.
