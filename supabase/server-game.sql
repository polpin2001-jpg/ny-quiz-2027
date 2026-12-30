-- Install the server-hosted rehearsal. All game tables are private.
begin;
create schema if not exists family_quiz;
revoke all on schema family_quiz from public, anon, authenticated;
set local search_path = family_quiz, pg_catalog;
create table if not exists rooms (
  id uuid primary key, host uuid not null, stage int not null default 1,
  round_no int not null default 1, card int not null default 0,
  phase text not null default 'rules', deadline timestamptz,
  paused_by text, paused_at timestamptz, resume_at timestamptz,
  reversed boolean default random() < 0.5
);
create table if not exists players (
  id bigint generated always as identity primary key, room uuid not null references rooms on delete cascade,
  token uuid not null, name text not null, avatar text not null, unique(room,token)
);
create table if not exists cards (
  round_no int, position int, data jsonb not null, primary key(round_no,position)
);
create table if not exists answers (
  player bigint references players on delete cascade, round_no int, card int,
  answer text not null default '', risk boolean not null default false,
  sent boolean not null default false, points numeric not null default 0, error numeric,
  correct boolean not null default false, primary key(player,round_no,card)
);
insert into cards values
(1,0,'{"asset": "a", "city": "Токио", "cities": ["tokyo", "токио"], "countries": ["japan", "японии", "япония"], "country": "Япония"}'),
(1,1,'{"asset": "b", "city": "Лондон", "cities": ["london", "лондон"], "countries": ["england", "uk", "united kingdom", "англия", "британии", "британию", "британия", "великобритания", "соединённое королевство"], "country": "Великобритания"}'),
(2,0,'{"word": "comer", "options": ["пить", "есть", "спать", "гулять"], "solution": "есть", "example": "Quiero comer. — Я хочу есть."}'),
(2,1,'{"word": "mesa", "options": ["стул", "дверь", "стол", "окно"], "solution": "стол", "example": "El libro está en la mesa. — Книга на столе."}'),
(3,0,'{"asset": "eto", "title": "Чашка с блюдцем Eto", "brand": "El Corte Inglés", "detail": "Белый фарфор · 450 мл", "cents": 795, "source": "https://www.elcorteingles.es/hogar/A15250712-2401556129593-pr-taza-de-desayuno-con-plato-eto-el-corte-ingles-blanco/"}'),
(3,1,'{"asset": "cactus", "title": "Цветущий кактус", "brand": "LEGO Botanicals", "detail": "Набор 11509 · 482 детали", "cents": 2999, "source": "https://www.elcorteingles.es/juguetes/A200264363-juego-de-construccion-cactus-en-flor-lego-botanicals-11509/"}'),
(4,0,'{"prompt": "Жители Индонезийских островов считают, что в каждом человеке, помимо его собственной души, живут еще две: одна в правом глазу, представляющая символ Луны, а вторая в левом, символ Солнца. Эти души островитяне называют одним словом — «атма». Назовите точно людей, о чьих душах идет речь.", "answer": "Отец и мать", "accepted": ["отец и мать", "мать и отец", "отца и матери", "матери и отца", "родители", "родителей", "мама и папа", "папа и мама"]}'),
(4,1,'{"prompt": "Героиня О. Генри, стенографистка в отеле, отличалась не только профессионализмом, но и твердым характером. О ней говорили так: «Никто лучше вас не умеет [три слова пропущено] запятые и постояльцев». Заполните пропуск.", "answer": "Поставить на место", "accepted": ["поставить на место", "ставить на место"]}'),
(5,0,'{"asset": "biscuit", "title": "Молочное печенье «Юбилейное»", "brand": "Юбилейное", "detail": "112 г", "cents": 3599, "source": "https://magnit.ru/product/1000147822-pechene_yubileynoe_molochnoe_112g?shopCode=112934&shopType=1"}'),
(5,1,'{"asset": "pretzel", "title": "Крендельки с морской солью Krutzel", "brand": "Krutzel", "detail": "250 г", "cents": 7499, "source": "https://magnit.ru/product/1000312602-krutzel_krendel_pk002_brettsel_s_morskoy_solyu_250g_floupak_zao_kdv_pavlovskiy_posad_12?shopCode=112934&shopType=1"}')
on conflict(round_no,position) do update set data=excluded.data;
create or replace function family_quiz.similar_word(a text,b text) returns boolean
language plpgsql immutable set search_path=pg_catalog as $$
declare i int; x text; y text;
begin
  if a=b then return true; end if;
  if length(b)<4 or abs(length(a)-length(b))>1 then return false; end if;
  if length(a)>length(b) then x=b; y=a; else x=a; y=b; end if;
  for i in 1..length(y) loop
    if substr(x,i,1)<>substr(y,i,1) then
      if length(x)<length(y) then return substr(x,i)=substr(y,i+1); end if;
      return substr(x,i+1)=substr(y,i+1) or
             substr(x,i)=reverse(substr(y,i,2))||substr(y,i+2);
    end if;
  end loop;
  return true;
end $$;

create or replace function family_quiz.matches(a text, variants jsonb) returns boolean
language sql immutable set search_path=pg_catalog,family_quiz as $$
  with input as (select regexp_split_to_array(translate(lower(trim(a,' .!?«»"')),'ё,','е '),'\s+') v)
  select exists(select from jsonb_array_elements_text(variants) e,
    lateral (select regexp_split_to_array(translate(lower(e),'ё','е'),'\s+') w) words,input
    where cardinality(w)=cardinality(v) and not exists(
      select from generate_subscripts(w,1) i where not similar_word(v[i],w[i])))
$$;

create or replace function public.family_game(code uuid, token uuid, payload jsonb default '{}')
returns jsonb language plpgsql security definer set search_path=pg_catalog,family_quiz as $$
declare
  r rooms%rowtype; initial rooms%rowtype; me players%rowtype; mine answers%rowtype;
  act text:=payload->>'action'; is_host boolean; actor text; t timestamptz;
  n int; seconds int; c jsonb; ans text; risked boolean; rowlist jsonb;
  review jsonb; g jsonb; ranking jsonb; final jsonb; ready jsonb; pause_name text;
  selected bigint; score numeric; price numeric; roster jsonb;
begin
  if code is null or token is null or octet_length(payload::text)>4096 then raise exception 'Invalid request'; end if;
  if act='create' then
    insert into rooms(id,host) values(code,token) on conflict do nothing;
  end if;
  select * into r from rooms where id=code for update;
  if not found then return '{"stage":0}'; end if;
  initial:=r;
  t:=clock_timestamp();
  is_host:=r.host=token;
  select * into me from players p where p.room=code and p.token=family_game.token;
  if r.stage=1 then
    if act='join' and not is_host and me.id is null and trim(coalesce(payload->>'name',''))<>''
       and (select count(*) from players where room=code)<4 then
      insert into players(room,token,name,avatar) values(code,token,left(trim(payload->>'name'),24),
        case when payload->>'avatar' in ('bear','gift','cone','cocoa','ornament') then payload->>'avatar' else 'cookie' end)
        returning * into me;
    elsif is_host and act='remove' then
      delete from players where room=code and id::text=payload->>'target';
    elsif is_host and act='ready' and exists(select 1 from players where room=code) then r.stage:=2;
    end if;
  elsif r.stage=2 and is_host and act='start' then r.stage:=3;
  elsif r.stage=3 and is_host and act='begin' then
    r.stage:=4; r.phase:='intro'; r.deadline:=t+interval '3.7 seconds';
  end if;
  select count(*) into n from cards where round_no=r.round_no;
  seconds:=case r.round_no when 1 then 30 when 2 then 20 else 60 end;
  actor:=case when is_host then 'host' else me.id::text end;
  if r.stage=4 and actor is not null then
    if r.resume_at<=t then
      r.deadline:=r.deadline+(r.resume_at-r.paused_at);
      r.paused_at:=null; r.paused_by:=null; r.resume_at:=null;
    end if;
    if r.phase='intro' and r.paused_at is null and t>=r.deadline then
      r.phase:='photo'; r.deadline:=r.deadline+make_interval(secs=>seconds);
    end if;
    select data into c from cards where round_no=r.round_no and position=
      case when r.round_no=1 and r.reversed then n-1-r.card else r.card end;
    if act='pause' and r.paused_at is null and (r.phase not in ('intro','photo') or t<r.deadline) then
      r.paused_by:=actor; r.paused_at:=t;
    elsif act='resume' and (is_host or actor=r.paused_by) and r.paused_at is not null and r.resume_at is null then
      r.resume_at:=t+interval '3 seconds';
    elsif r.paused_at is null and payload->>'number'=r.round_no::text and payload->>'card'=r.card::text then
      if r.phase='photo' and t<r.deadline and me.id is not null and act in ('draft','answer') then
        ans:=left(trim(coalesce(case when r.round_no=4 then payload#>>'{value,answer}' else payload->>'value' end,'')),100);
        risked:=r.round_no=4 and coalesce(payload#>'{value,risk}'='true'::jsonb,false);
        if r.round_no in (3,5) and ans !~ '^[0-9]{1,12}$' then ans:=''; end if;
        if r.round_no=2 and not (c->'options' ? ans) then ans:=''; end if;
        insert into answers(player,round_no,card,answer,risk,sent) values(me.id,r.round_no,r.card,ans,risked,act='answer' and ans<>'')
        on conflict(player,round_no,card) do update set answer=excluded.answer,risk=excluded.risk,sent=excluded.sent where not answers.sent;
        if not exists(select from players p where p.room=code and not exists(
          select from answers a where a.player=p.id and a.round_no=r.round_no and a.card=r.card and a.sent)) then r.deadline:=t; end if;
      elsif r.phase='photo' and is_host and act='skip' then r.deadline:=t;
      elsif r.phase='review' and is_host then
        select id into selected from players where room=code and id::text=payload->>'target';
        if act='correct' and r.round_no in (1,2) and payload->>'value' in ('0','0.5','1') then
          update answers set points=(payload->>'value')::numeric where player=selected and round_no=r.round_no and card=r.card;
        elsif act='judge' and r.round_no=4 and jsonb_typeof(payload->'value')='boolean' then
          update answers set correct=(payload->>'value')::boolean, points=case when answer='' then 0
            when (payload->>'value')::boolean then case when risk then 2 else 1 end when risk then -1 else 0 end
            where player=selected and round_no=r.round_no and card=r.card;
        elsif act='next' then
          if r.card+1=n then r.phase:='done';
          else r.card:=r.card+1; end if;
        end if;
      end if;
    end if;
    if r.paused_at is null and is_host and act='nextRound' and r.phase='done'
       and payload->>'number'=r.round_no::text and r.round_no<5 then
      r.round_no:=r.round_no+1; r.card:=0; r.phase:='rules';
      select count(*) into n from cards where round_no=r.round_no;
    elsif r.paused_at is null and is_host and r.phase='rules' and act in ('beginWords','beginPrices','beginQuiz')
       and payload->>'number'=r.round_no::text then
      r.phase:='intro'; r.deadline:=t+interval '3.7 seconds';
    end if;
    if r.phase='photo' and r.paused_at is null and t>=r.deadline then
      insert into answers(player,round_no,card) select id,r.round_no,r.card from players where room=code on conflict do nothing;
      price:=round((c->>'cents')::numeric/100);
      update answers a set correct=case r.round_no when 4 then matches(answer,c->'accepted') else false end,
        error=case when r.round_no in (3,5) then abs(nullif(answer,'')::numeric-price) end,
        points=case when answer='' then 0 when r.round_no=1 then case when matches(answer,c->'cities') then 1 when matches(answer,c->'countries') then 0.5 else 0 end
          when r.round_no=2 then (answer=c->>'solution')::int when r.round_no=4 then case when matches(answer,c->'accepted') then
          case when risk then 2 else 1 end when risk then -1 else 0 end else 0 end
        from players p where p.room=code and p.id=a.player and a.round_no=r.round_no and a.card=r.card;
      if r.round_no in (3,5) then
        select min(a.error) into score from answers a join players p on p.id=a.player where p.room=code and a.round_no=r.round_no and a.card=r.card;
        update answers a set points=1 from players p where p.id=a.player and p.room=code and a.round_no=r.round_no and a.card=r.card and a.error=score;
      end if;
      if r.card+1<n then
        r.card:=r.card+1;
        r.deadline:=t+make_interval(secs=>seconds);
      else
        r.card:=0;
        r.phase:='reveal';
        r.deadline:=t+interval '3 seconds';
      end if;
    end if;
    select data into c from cards where round_no=r.round_no and position=
      case when r.round_no=1 and r.reversed then n-1-r.card else r.card end;
    if r.phase='reveal' and r.paused_at is null and t>=r.deadline then
      r.phase:='review';
    end if;
    select * into mine from answers where player=me.id and round_no=r.round_no and card=r.card;
    if r.phase='review' and r.paused_at is null then
      select jsonb_agg(jsonb_build_object('id',p.id::text,'name',p.name,'avatar',p.avatar,'answer',a.answer,'risk',a.risk,
        'correct',a.correct,'error',a.error,'points',a.points) order by a.error nulls last,p.id) into rowlist
        from answers a join players p on a.player=p.id where p.room=code and a.round_no=r.round_no and a.card=r.card;
      review:=jsonb_build_object('rows',rowlist,'last',r.card+1=n,'city',coalesce(c->'city',c->'solution'),'country',coalesce(c->'country',c->'example'),
        'source',c->'source','cents',c->'cents','target',round((c->>'cents')::numeric/100),'solution',c->'answer');
    end if;
    if r.phase='done' then
      with totals as (select p.id,p.name,p.avatar,array(select coalesce(sum(a.points),0) from generate_series(1,5) s
        left join answers a on a.player=p.id and a.round_no=s group by s order by s) rounds,
        (select coalesce(sum(points),0) from answers where player=p.id) total from players p where p.room=code)
      select jsonb_agg(jsonb_build_array(name,total,avatar) order by total desc,id),
        jsonb_agg(jsonb_build_object('name',name,'rounds',rounds,'total',total) order by total desc,id) into ranking,final from totals;
    end if;
    if is_host then select jsonb_agg(p.name order by p.id) into ready from players p join answers a on a.player=p.id
      where p.room=code and a.round_no=r.round_no and a.card=r.card and a.sent; end if;
    if r.paused_by='host' then pause_name:='Ведущая';
    else select name into pause_name from players where room=code and id::text=r.paused_by; end if;
    if r.phase not in ('photo','review') or r.paused_at is not null then c:=null; end if;
    g:=jsonb_build_object('number',r.round_no,'card',r.card,'count',n,'phase',r.phase,
      'remaining',greatest(0,ceil(extract(epoch from r.deadline-coalesce(r.paused_at,t)))),'paused',pause_name,
      'canResume',actor=r.paused_by or is_host,'countdown',ceil(extract(epoch from r.resume_at-t)),
      'ready',coalesce(ready,'[]'),'scores',coalesce(ranking,'[]'),'final',coalesce(final,'[]'),
      'image',c->'asset','word',c->'word','options',c->'options','question',c->'prompt','review',review,
      'product',case when c ? 'cents' then jsonb_build_object('title',c->'title','brand',c->'brand','detail',c->'detail') end,
      'currency',case when r.round_no=5 then '₽' else '€' end,'value',coalesce(mine.answer,''),'sent',coalesce(mine.sent,false),'risk',coalesce(mine.risk,false));
  end if;
  if initial is distinct from r then
    update rooms set stage=r.stage,round_no=r.round_no,card=r.card,phase=r.phase,deadline=r.deadline,
      paused_at=r.paused_at,paused_by=r.paused_by,resume_at=r.resume_at where id=code;
  end if;
  if is_host and r.stage<4 then select jsonb_object_agg(id::text,jsonb_build_object('name',name,'avatar',avatar,'ok',true))
    into roster from players where room=code; end if;
  return jsonb_build_object('stage',r.stage,'count',n,'game',g,'players',coalesce(roster,'{}'),
    'me',case when me.id is not null then jsonb_build_object('name',me.name,'avatar',me.avatar,'ok',true) end);
end $$;
revoke all on function public.family_game(uuid,uuid,jsonb) from public;
grant execute on function public.family_game(uuid,uuid,jsonb) to anon,authenticated;
commit;
