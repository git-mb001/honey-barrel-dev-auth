##
##  Crontab Status (submenu)
##
Czy moglbys dodac do glownego Menu, po CRONTABS kolejne pod-menu w tym samym stylu z nazwa: CRONTABS STATUS. W nowym podmenu bedzie podobny uklad jak w SETTINGS, bedzie to listing plikow/logow CRONTAB-a.. np. wszystkie wpisy z /var/log/syslog, ktore koresponduja do CRON-a. Np: Crontab syslogs: for company in `cat /var/log/syslog |awk -F' ' '{ if ( $0 ~ "CRON" ) { print $NF }}' |grep "Generator" |cut -d':' -f2 |sed s'/)//'g`; do echo -e "${company} :: `cat /var/log/syslog |awk -F' ' '{ if (( $0 ~ "CRON" ) && ( $0 ~ "${company}" )) { print }}'`/n"; done



