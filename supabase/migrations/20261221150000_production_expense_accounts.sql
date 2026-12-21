-- Production expense accounts. 6.11 already exists as Installation Consumables.
insert into public.accounting_accounts
(account_code,name_ar,name_en,parent_id,account_type,normal_balance,is_contra,is_posting,is_active,description)
select v.code,v.name_ar,v.name_en,
       (select id from public.accounting_accounts where account_code='6'),
       'expense','debit',false,true,true,v.description
from (values
 ('6.17','خامات ومستلزمات تصنيع','Manufacturing Materials and Supplies','خامات ومستلزمات مباشرة مستخدمة في تصنيع وتنفيذ الأجنحة والمشروعات'),
 ('6.18','مصنعيات ومقاولون خارجيون','External Fabrication and Contractors','مصنعيات الفنيين ومقاولي الباطن خارج العمالة اليومية'),
 ('6.19','طباعة ورسومات وإعلانات','Printing, Graphics and Advertising','الطباعة والتصميم والبنرات والتصوير والإعلانات الخاصة بالمشروعات'),
 ('6.20','ضيافة وإعاشة مواقع العمل','Site Meals and Hospitality','الأكل والضيافة والإعاشة الخاصة بفرق العمل في المواقع'),
 ('6.21','إيجار أدوات ومعدات','Tools and Equipment Rental','إيجار الترولي والأدوات والمعدات المستخدمة في التنفيذ'),
 ('6.22','رسوم ومشاركة المعارض','Exhibition Fees and Participation','رسوم الاشتراك والمشاركة في المعارض'),
 ('6.23','فرش وديكور الأجنحة','Booth Furnishing and Decoration','الفرش والديكور المستخدم في تجهيز الأجنحة')
) as v(code,name_ar,name_en,description)
where not exists(select 1 from public.accounting_accounts a where a.account_code=v.code);