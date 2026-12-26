# Pure path calculations needed by portable libraries. File.open is a narrow
# initialization-only host bridge; other filesystem access remains unavailable.
class File
  def self.join(*parts)
    __join_paths(parts, [])
  end

  def self.__join_paths(parts, parents)
    return ''.b if parts.empty?

    path = nil
    parts.each do |part|
      if part.__core_type(Array)
        depth = 0
        while depth < parents.length
          raise ArgumentError, 'recursive array' if parents[depth].equal?(part)
          depth += 1
        end
        part = __join_paths(part, parents + [part])
      elsif !part.__core_type(String)
        part = part.__send__(:to_path) if part.respond_to?(:to_path, true)
        unless part.__core_type(String)
          raise TypeError, 'no implicit conversion into String' unless part.respond_to?(:to_str, true)
          part = part.__send__(:to_str)
          raise TypeError, 'no implicit conversion into String' unless part.__core_type(String)
        end
      end
      raise ArgumentError, 'string contains null byte' if part.include?("\0")

      if path.nil?
        path = part.dup
      else
        # A leading separator replaces the previous run of separators.
        # Otherwise preserve that run or insert one when it is missing.
        if part.getbyte(0) == 47
          path = path.byteslice(0, __join_path_end(path))
        elsif path.getbyte(-1) != 47
          path = path + File::SEPARATOR
        end
        path = path + part
      end
    end
    path
  end

  def self.__join_path_end(path)
    length = path.bytesize
    while length > 0 && path.getbyte(length - 1) == 47
      length -= 1
    end
    length
  end

  def self.basename(path,*suffix_arguments)
    raise ArgumentError, 'wrong number of arguments' if suffix_arguments.length>1
    suffix_given=suffix_arguments.length==1
    suffix=suffix_arguments[0] if suffix_given
    unless path.__core_type(String)
      if path.respond_to?(:to_path,true)
        path=path.__send__(:to_path)
      else
        raise TypeError, 'no implicit conversion into String' unless path.respond_to?(:to_str,true)
        path=path.__send__(:to_str)
      end
      raise TypeError, 'no implicit conversion into String' unless path.__core_type(String)
    end
    raise ArgumentError, 'path name contains null byte' if path.include?("\0")
    if suffix_given
      unless suffix.__core_type(String)
        raise TypeError, 'no implicit conversion into String' unless suffix.respond_to?(:to_str,true)
        suffix=suffix.__send__(:to_str)
        raise TypeError, 'no implicit conversion into String' unless suffix.__core_type(String)
      end
      raise ArgumentError, 'string contains null byte' if suffix.include?("\0")
    end
    text=path
    while text.length>1 && text.end_with?(File::SEPARATOR)
      text=text[0,text.length-1]
    end
    return File::SEPARATOR if text.length>0 && text[0,1]==File::SEPARATOR && text.index(File::SEPARATOR)==text.length-1
    index=text.rindex(File::SEPARATOR)
    name=index.__core_nil ? text : text[index+1,text.length-index-1]
    if suffix_given
      if suffix=='.*'
        dot=name.rindex('.')
        if dot && dot>0
          has_base=false; index=0
          while index<dot
            has_base=true if name[index,1]!='.'
            index+=1
          end
          name=name[0,dot] if has_base
        end
      elsif suffix.length>0 && name.length>suffix.length && name.end_with?(suffix)
        name=name[0,name.length-suffix.length]
      end
    end
    name
  end

  def self.dirname(path, level=1)
    raise TypeError, 'path must be a String' unless path.__core_type(String)
    level=level.__to_int
    raise ArgumentError, 'level must be >= 0' if level<0
    while level>0
      text=path
      while text.length>1 && text.end_with?(File::SEPARATOR)
        text=text[0,text.length-1]
      end
      index=text.rindex(File::SEPARATOR)
      if index.__core_nil
        path='.'
      elsif index==0
        path=File::SEPARATOR
      else
        path=text[0,index]
        while path.length>1 && path.end_with?(File::SEPARATOR)
          path=path[0,path.length-1]
        end
      end
      level-=1
    end
    path
  end
end
