# Calendar arithmetic is performed in Ruby inside the guest. Only the wall
# clock and the local timezone are supplied by the environment.
class Time
  include Comparable
  MONTHS=%w[January February March April May June July August September October November December]
  DAYS=%w[Sunday Monday Tuesday Wednesday Thursday Friday Saturday]
  def self.__number(value)
    raise TypeError unless value.__core_type(Numeric)
    raise FloatDomainError if value.respond_to?(:finite?) && !value.finite?
    value
  end
  def self.__offset(value)
    return nil if value.__core_nil
    if value.__core_type(String)
      return 0 if value=='Z' || value=='UTC'
      raise ArgumentError unless value.size==6 && (value[0]=='+' || value[0]=='-') && value[3]==':'
      digits=value[1,2]+value[4,2];i=0
      while i<digits.size
        raise ArgumentError unless digits[i]>='0' && digits[i]<='9'
        i+=1
      end
      h=value[1,2].to_i;m=value[4,2].to_i
      raise ArgumentError if h>23 || m>59
      return (h*3600+m*60)*(value[0]=='-' ? -1 : 1)
    end
    value=value.to_int
    raise ArgumentError if value<=-86400 || value>=86400
    value
  end
  def self.__days(y,m,d)
    y-=1 if m<=2
    era=y.div(400);yoe=y-era*400;mp=m+(m>2 ? -3 : 9)
    era*146097+yoe*365+yoe.div(4)-yoe.div(100)+(153*mp+2).div(5)+d-1-719468
  end
  def self.__make(sec,nano,offset,utc=false)
    value=allocate
    value.__send__(:__set,sec,nano,offset,utc)
    value
  end
  def self.at(value,*rest,**options)
    raise ArgumentError if rest.size>2
    options.each_key{|key|raise ArgumentError unless key==:in}
    if value.__core_type(Time)
      raise TypeError unless rest.empty?
      return options.key?(:in) ? value.getlocal(options[:in]) : __make(value.to_i,value.nsec,value.utc_offset,value.utc?)
    end
    usec=rest.empty? ? 0 : rest[0]
    unit=rest.size<2 ? :microsecond : rest[1]
    scale=case unit
    when :microsecond, :usec then 1000
    when :millisecond then 1000000
    when :nanosecond, :nsec then 1
    else raise ArgumentError
    end
    value=__number(value);usec=__number(usec);sec=value.floor
    __make(sec,((value-sec)*1000000000).round+(usec*scale).round,__offset(options[:in]),options[:in]=='UTC' || options[:in]=='Z')
  end
  def self.now
    at(__clock_millis/1000.0)
  end
  def self.__calendar(utc,args)
    if args.size==10
      s,mi,h,d,m,y=args
      args=[y,m,d,h,mi,s]
    end
    raise ArgumentError if args.empty? || args.size>7
    y=args[0].to_int;m=(args[1]||1);d=(args[2]||1).to_int
    if m.__core_type(String)
      at=MONTHS.index{|name|name[0,3].downcase==m[0,3].downcase}
      m=at ? at+1 : m.to_i
    end
    m=m.to_int;h=(args[3]||0).to_int;mi=(args[4]||0).to_int;s=__number(args[5]||0);us=__number(args[6]||0)
    raise ArgumentError if m<1 || m>12 || d<1 || d>31 || h<0 || h>24 || mi<0 || mi>59 || s<0 || s>=61 || (h==24 && (mi!=0 || s!=0))
    sec=s.floor
    epoch=utc ? __days(y,m,d)*86400+h*3600+mi*60+sec : __local_epoch(y,m,d,h,mi,sec).to_i
    __make(epoch,((s-sec)*1000000000).round+(us*1000).round,utc ? 0 : nil,utc)
  end
  def self.utc(*args);__calendar(true,args);end
  def self.gm(*args);utc(*args);end
  def self.local(*args);__calendar(false,args);end
  def self.mktime(*args);local(*args);end
  def self.new(*args,**options)
    options.each_key{|key|raise ArgumentError unless key==:in}
    raise ArgumentError if args.size>7 || (args.size==7 && options.key?(:in))
    if args.empty?
      value=now
      return options.key?(:in) ? value.getlocal(options[:in]) : value
    end
    zone_arg=args.size==7 ? args.pop : options[:in]
    return local(*args) if zone_arg.__core_nil
    zone=__offset(zone_arg);value=utc(*args)
    __make(value.to_i-zone,value.nsec,zone,zone_arg=='UTC' || zone_arg=='Z')
  end
  def __set(sec,nano,offset,utc)
    @seconds=sec+nano.div(1000000000);@nanos=nano%1000000000;@offset=offset;@utc=utc
    self
  end
  def to_i;@seconds;end
  alias tv_sec to_i
  def to_f;@seconds+@nanos/1000000000.0;end
  def nsec;@nanos;end
  alias tv_nsec nsec
  def usec;@nanos.div(1000);end
  alias tv_usec usec
  def utc?;@utc;end
  alias gmt? utc?
  def utc_offset;@offset.__core_nil ? Time.__local_offset(@seconds) : @offset;end
  alias gmt_offset utc_offset
  alias gmtoff utc_offset
  def dst?;@offset.__core_nil && Time.__local_dst(@seconds)!=0;end
  alias isdst dst?
  def zone
    return 'UTC' if utc?
    return nil unless @offset.__core_nil
    __zone_text(false)
  end
  def getutc;Time.__make(@seconds,@nanos,0,true);end
  alias getgm getutc
  def getlocal(offset=nil);Time.__make(@seconds,@nanos,Time.__offset(offset),false);end
  def utc
    raise FrozenError if __core_frozen
    @offset=0;@utc=true;self
  end
  alias gmtime utc
  def localtime(offset=nil)
    raise FrozenError if __core_frozen
    @offset=Time.__offset(offset);@utc=false;self
  end
  def +(value)
    value=Time.__number(value);seconds=value.floor
    Time.__make(@seconds+seconds,@nanos+((value-seconds)*1000000000).round,@offset,@utc)
  end
  def -(value)
    return (@seconds-value.to_i).to_f+(@nanos-value.nsec).to_f/1000000000.0 if value.__core_type(Time)
    self+(-Time.__number(value))
  end
  def <=>(other)
    return nil unless other.__core_type(Time)
    result=@seconds<=>other.to_i
    result==0 ? @nanos<=>other.nsec : result
  end
  def ==(other);other.__core_type(Time) && @seconds==other.to_i && @nanos==other.nsec;end
  alias eql? ==
  def hash;@seconds.hash ^ @nanos.hash;end
  def __fields
    local=@seconds+utc_offset;days=local.div(86400);secs=local%86400
    z=days+719468;era=z.div(146097);doe=z-era*146097
    yoe=(doe-doe.div(1460)+doe.div(36524)-doe.div(146096)).div(365)
    y=yoe+era*400;doy=doe-(365*yoe+yoe.div(4)-yoe.div(100));mp=(5*doy+2).div(153)
    d=doy-(153*mp+2).div(5)+1;m=mp+(mp<10 ? 3 : -9);y+=1 if m<=2
    [y,m,d,secs.div(3600),(secs%3600).div(60),secs%60,(days+4)%7,days-Time.__days(y,1,1)+1]
  end
  def year;__fields[0];end
  def mon;__fields[1];end
  alias month mon
  def mday;__fields[2];end
  alias day mday
  def hour;__fields[3];end
  def min;__fields[4];end
  def sec;__fields[5];end
  def wday;__fields[6];end
  def yday;__fields[7];end
  def sunday?;wday==0;end
  def monday?;wday==1;end
  def tuesday?;wday==2;end
  def wednesday?;wday==3;end
  def thursday?;wday==4;end
  def friday?;wday==5;end
  def saturday?;wday==6;end
  def to_a;[sec,min,hour,mday,mon,year,wday,yday,dst?,zone];end
  def __pad(value,width,pad='0');value.to_s.rjust(width,pad);end
  def __zone_text(colon)
    offset=utc_offset;sign=offset<0 ? '-' : '+';offset=offset.abs
    sign+__pad(offset.div(3600),2)+(colon ? ':' : '')+__pad((offset%3600).div(60),2)
  end
  def to_s;strftime('%Y-%m-%d %H:%M:%S')+' '+(utc? ? 'UTC' : __zone_text(false));end
  alias inspect to_s
  def iso8601(precision=0)
    text=strftime('%Y-%m-%dT%H:%M:%S')
    text+='.'+__pad(nsec,9)[0,precision].ljust(precision,'0') if precision>0
    text+(utc? ? 'Z' : __zone_text(true))
  end
  alias xmlschema iso8601
  def self.iso8601(text)
    text=text.__to_str
    raise ArgumentError unless text.size>=20 && text[4]=='-' && text[7]=='-' && text[10]=='T' && text[13]==':' && text[16]==':'
    fields=[text[0,4],text[5,2],text[8,2],text[11,2],text[14,2],text[17,2]].map{|part|part.to_i}
    index=19;nano=0
    if text[index]=='.'
      index+=1;start=index
      index+=1 while index<text.size && text[index]>='0' && text[index]<='9'
      raise ArgumentError if index==start
      nano=text[start,index-start].ljust(9,'0')[0,9].to_i
    end
    zone=text[index,text.size-index];offset=__offset(zone)
    value=utc(*fields)
    __make(value.to_i-offset,nano,offset,zone=='Z')
  end
  def self.parse(text);iso8601(text);end
  def self.xmlschema(text);iso8601(text);end
  def __iso_week
    day=Time.__days(year,mon,mday);thursday=day+(4-(wday==0 ? 7 : wday))
    y=Time.__make(thursday*86400,0,0,true).year
    first=Time.__days(y,1,4);monday=first-((first+3)%7)
    [y,(day-monday).div(7)+1]
  end
  def strftime(format)
    format=format.__to_str;out='';i=0;f=__fields
    while i<format.size
      char=format[i];i+=1
      if char!='%';out+=char;next;end
      flags='';width=''
      while i<format.size && '-_0^#:'.include?(format[i]);flags+=format[i];i+=1;end
      while i<format.size && format[i]>='0' && format[i]<='9';width+=format[i];i+=1;end
      code=format[i];i+=1;n=nil;size=2;pad=flags.include?('_') ? ' ' : '0'
      case code
      when 'Y';n=f[0];size=4
      when 'y';n=f[0]%100
      when 'C';n=f[0].div(100)
      when 'm';n=f[1]
      when 'd','e';n=f[2];pad=' ' if code=='e' && !flags.include?('0')
      when 'H','k';n=f[3];pad=' ' if code=='k'
      when 'I','l';n=(f[3]+11)%12+1;pad=' ' if code=='l'
      when 'M';n=f[4]
      when 'S';n=f[5]
      when 'j';n=f[7];size=3
      when 'w';n=f[6];size=1
      when 'u';n=f[6]==0 ? 7 : f[6];size=1
      when 's';n=to_i;size=1
      when 'U';n=(f[7]+6-f[6]).div(7)
      when 'W';n=(f[7]+6-(f[6]+6)%7).div(7)
      when 'G';n=__iso_week[0];size=4
      when 'g';n=__iso_week[0]%100
      when 'V';n=__iso_week[1]
      when 'a';text=DAYS[f[6]][0,3]
      when 'A';text=DAYS[f[6]]
      when 'b','h';text=MONTHS[f[1]-1][0,3]
      when 'B';text=MONTHS[f[1]-1]
      when 'p';text=f[3]<12 ? 'AM' : 'PM'
      when 'P';text=f[3]<12 ? 'am' : 'pm'
      when 'z';text=__zone_text(flags.include?(':'))
      when 'Z';text=utc? ? 'UTC' : (zone || '')
      when 'L';text=__pad(nsec,9)[0,3]
      when 'N';text=__pad(nsec,9)[0,width.empty? ? 9 : width.to_i].ljust(width.empty? ? 9 : width.to_i,'0')
      when 'F';text=strftime('%Y-%m-%d')
      when 'T','X';text=strftime('%H:%M:%S')
      when 'R';text=strftime('%H:%M')
      when 'D','x';text=strftime('%m/%d/%y')
      when 'c';text=strftime('%a %b %e %H:%M:%S %Y')
      when 'r';text=strftime('%I:%M:%S %p')
      when 'v';text=strftime('%e-%b-%Y')
      when 'n';text="\n"
      when 't';text="\t"
      when '%';text='%'
      else;text='%'+(code || '')
      end
      text=n.to_s.rjust(flags.include?('-') ? 0 : (width.empty? ? size : width.to_i),pad) unless n.__core_nil
      text=text.upcase if flags.include?('^')
      out+=text
    end
    out
  end
  def asctime;strftime('%a %b %e %H:%M:%S %Y');end
  alias ctime asctime
end
